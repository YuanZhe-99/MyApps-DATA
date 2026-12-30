part of 'replica.dart';

/// Registered files retain their logical names after a device opts into v2.
/// Only the worker accesses SQLite. The old files remain untouched on disk.
final class ReplicaWorkspace implements StorageAdapter {
  /// Purpose: Bind one application's storage and registered module codecs.
  /// Inputs: Stable application ID, codec and original storage adapter.
  /// Returns: A lazy workspace. Side effects: None. Notes: No network on open.
  ReplicaWorkspace(this.appId, this.codec, this.storage, {this.client});
  final String appId;
  final ReplicaMigration codec;
  final StorageAdapter storage;
  final http.Client? client;
  final state = ValueNotifier<ReplicaStatus?>(null);
  final _changes = StreamController<int>.broadcast();
  final _queue = AtomicWriteQueue();
  final _transactions = AtomicWriteQueue();
  ({String endpoint, DateTime until})? _probe;
  final _reads = Expando<({String? json, String path})>();
  Replica? _db;
  Directory? _directory;
  ReplicaSync? _sync;
  bool _changed = false;
  bool _refreshImages = false;
  Future<Replica?>? _opening;

  /// Purpose: Notify the application scheduler after a durable local change.
  /// Inputs: None. Returns: Local revisions. Side effects: None. Notes: Excludes pulls.
  Stream<int> get localChanges => _changes.stream;

  /// Purpose: Resolve the private replica root independently of legacy file names.
  /// Inputs: Storage root. Returns: Active directory. Side effects: None. Notes: No creation.
  static Directory _active(Directory dir) =>
      Directory(p.join(dir.absolute.path, '.replica-v2', 'active'));

  /// Purpose: Route a WebDAV configuration or journal to the correct protocol.
  /// Inputs: Original directory. Returns: Active configuration directory.
  /// Side effects: Checks the activation boundary. Notes: Malformed activation fails closed.
  static Directory protocolDirectory(Directory dir) {
    final active = _active(dir);
    if (FileSystemEntity.isLinkSync(active.parent.path)) {
      throw StateError('Unsafe replica path');
    }
    final kind = FileSystemEntity.typeSync(active.path, followLinks: false);
    if (kind == FileSystemEntityType.notFound) return dir;
    if (kind != FileSystemEntityType.directory ||
        FileSystemEntity.typeSync(
              p.join(active.path, 'replica.sqlite'),
              followLinks: false,
            ) !=
            FileSystemEntityType.file) {
      throw StateError('Incomplete active replica');
    }
    return active;
  }

  /// Purpose: Give the scheduler an isolated journal for each protocol.
  /// Inputs: None. Returns: Journal root. Side effects: Reads the storage path. Notes: Preferences remain device-local.
  @override
  Future<Directory> getAppDir() async =>
      protocolDirectory(await storage.getAppDir());
  @override
  Future<Map<String, dynamic>> readConfig() => storage.readConfig();
  @override
  Future<void> writeConfig(Map<String, dynamic> config) =>
      storage.writeConfig(config);

  /// Purpose: Serialize activation, local transactions and replacement operations.
  /// Inputs: A callback. Returns: Its result. Side effects: Queues it without blocking the UI.
  /// Notes: Ordinary network transfers never own this queue.
  Future<T> _exclusive<T>(Future<T> Function() action) async {
    late T result;
    await _queue.enqueue(() async {
      result = await action();
    });
    return result;
  }

  /// Purpose: Open an existing database exactly once and recover its view after a crash.
  /// Inputs: Directory chosen by the app. Returns: Active replica, or null on v1.
  /// Side effects: Opens the worker and validates binding. Notes: Never creates a missing active database.
  Future<Replica?> _current([Directory? root]) async {
    final dir = root ?? await storage.getAppDir();
    final location = protocolDirectory(dir);
    if (_db != null) {
      if (!p.equals(_directory!.path, location.absolute.path)) {
        throw StateError('Active storage moved');
      }
      return _db;
    }
    if (identical(dir, location)) return null;
    if (_opening != null) return _opening!;
    try {
      return await (_opening = _open(location));
    } finally {
      _opening = null;
    }
  }

  Future<Replica> _open(Directory location) async {
    final db = await Replica.open(location, appId: appId);
    try {
      await _bindCodec(db, codec);
      final status = await db.status();
      if (status.dataset == null) throw StateError('Unbound active database');
      await db._run((ledger) => ledger.projectImages());
      _directory = location;
      _db = db;
      state.value = status;
      return db;
    } catch (_) {
      await db.close();
      rethrow;
    }
  }

  static Future<void> _bindCodec(Replica db, ReplicaMigration codec) =>
      db._run<void>((ledger) {
        ledger.codec = codec;
      });

  /// Purpose: Identify the active protocol before dispatching operations.
  /// Inputs: Optional explicit root. Returns: True for a validated active store.
  /// Side effects: May reopen the worker. Notes: Missing or corrupt SQLite never falls back to v1.
  Future<bool> enabled([Directory? dir]) async => await _current(dir) != null;

  /// Purpose: Identify a pending file operation that must finish before setup.
  /// Inputs: None. Returns: Whether the host should offer manual recovery.
  /// Side effects: Reads the previous session's local journal only.
  /// Notes: A saved account by itself never authorizes file synchronization.
  Future<bool> needsRecovery() async {
    final dir = await storage.getAppDir();
    if (await enabled(dir)) return false;
    try {
      await _checkLegacy(dir);
      return false;
    } on ReplicaSetupException catch (error) {
      return error.issue == ReplicaSetupIssue.legacyConflict ||
          error.issue == ReplicaSetupIssue.legacyUncertain;
    }
  }

  /// Purpose: Supply the directory for local image views and new staged images.
  /// Inputs: None. Returns: The original directory or a private projection.
  /// Side effects: Repairs interrupted projections. Notes: Original v1 media remains isolated.
  Future<Directory> assets() async {
    final dir = await storage.getAppDir();
    final db = await _current(dir);
    if (db == null) return dir;
    if (_refreshImages) {
      await db._run((ledger) => ledger.projectImages());
      _refreshImages = false;
    }
    return Directory(p.join(_directory!.path, 'view'));
  }

  /// Purpose: Supply a read-through profile file to an existing file-based profile adapter.
  /// Inputs: Registered profile file name. Returns: Image and profile view.
  /// Side effects: Refreshes the derived file only when changed. Notes: Writes always return to SQLite.
  Future<Directory> profileDirectory(String name) => _exclusive(() async {
    final dir = await assets();
    final db = _db;
    if (db == null) return dir;
    final file = File(p.join(dir.path, name));
    final json = await db._document(name);
    if (json == null) {
      if (await file.exists()) await file.delete();
    } else if (!await file.exists() || await file.readAsString() != json) {
      await atomicWriteString(file, json);
    }
    return dir;
  });

  /// Purpose: Resolve a module through the current authority.
  /// Inputs: Original logical file. Returns: JSON text or null when absent.
  /// Side effects: Retains a compare-before-write token for this file handle.
  /// Notes: A batch reads its own uncommitted writes.
  Future<String?> read(File file) async {
    final dir = file.parent;
    final name = p.basename(file.path);
    if (!codec.registry.byFileName.containsKey(name)) {
      throw ArgumentError('Unknown module');
    }
    final db = await _current(dir);
    final batch = Zone.current[this] as _DocumentBatch?;
    if (batch != null && batch.open && batch.files.containsKey(name)) {
      return batch.files[name];
    }
    final value = db == null
        ? (await file.exists() ? await file.readAsString() : null)
        : await db._document(name);
    _reads[file] = (
      json: value,
      path: db == null ? dir.absolute.path : _directory!.path,
    );
    return value;
  }

  /// Purpose: Commit a legacy model serialization through the active store.
  /// Inputs: File, JSON and the app's original v1 atomic writer. Returns: Completion.
  /// Side effects: Changes one module and its pending index. Notes: Unrelated files are rejected.
  Future<void> write(
    File file,
    String text,
    Future<void> Function(File, String) legacy,
  ) async {
    final name = p.basename(file.path);
    if (!codec.registry.byFileName.containsKey(name)) {
      throw ArgumentError('Unknown module');
    }
    final batch = Zone.current[this] as _DocumentBatch?;
    if (batch != null && batch.open) {
      batch.files[name] = text;
      return;
    }
    await _exclusive(() async {
      final dir =
          _directory != null &&
              p.equals(
                file.parent.absolute.path,
                p.join(_directory!.path, 'view'),
              )
          ? _directory!.parent.parent
          : file.parent;
      final db = await _current(dir);
      final before = _reads[file];
      if (before != null &&
          !p.equals(
            before.path,
            db == null ? dir.absolute.path : _directory!.path,
          )) {
        throw StateError('Store changed while editing');
      }
      if (db == null) {
        await legacy(file, text);
        return;
      }
      final rev = (await db.status()).revision;
      if (before != null && before.json != await db._document(name)) {
        throw StateError('Stale module');
      }
      await _save(db, {name: text}, {}, rev, 'local');
    });
  }

  /// Purpose: Group related app saves without a network or UI callback inside SQLite.
  /// Inputs: An asynchronous operation. Returns: Its result after all writes commit.
  /// Side effects: Stages registered writes in the calling zone and commits once.
  /// Notes: Existing queues and file behavior are preserved on legacy installations.
  Future<T> transaction<T>(Future<T> Function() operation) async {
    if ((Zone.current[this] as _DocumentBatch?)?.open == true ||
        !await enabled()) {
      return operation();
    }
    late T result;
    await _transactions.enqueue(() async {
      final db = _db!;
      final rev = (await db.status()).revision;
      final batch = _DocumentBatch();
      try {
        result = await runZoned(operation, zoneValues: {this: batch});
      } finally {
        batch.open = false;
      }
      if (batch.files.isNotEmpty) {
        await _exclusive(() => _save(db, batch.files, {}, rev, 'local'));
      }
    });
    return result;
  }

  Future<void> _save(
    Replica db,
    Map<String, String> files,
    Map<String, Uint8List> images,
    int revision,
    String source,
  ) async {
    final after = await db._run(
      (ledger) => ledger.saveDocuments(files, images, revision, source),
    );
    state.value = await db.status();
    if (after != revision) _changes.add(after);
  }

  /// Purpose: Capture one coherent SQLite snapshot for a full backup or ZIP.
  /// Inputs: Owner directory. Returns: Null on v1. Side effects: Reads verified blobs.
  /// Notes: Export omits the database, credentials, receipts and inactive files.
  Future<ReplicaExport?> export(Directory dir) async =>
      (await _current(dir))?._run((ledger) => ledger.exportDocuments());

  /// Purpose: Archive pending changes from the active database.
  /// Inputs: Owner, retention policy and optional protection label. Returns: Manifest file.
  /// Side effects: Stores immutable backup objects. Notes: Unchanged revisions reuse the last point.
  Future<File?> archive(
    Directory dir,
    int retention, {
    bool protect = false,
  }) async {
    final db = await _current(dir);
    if (db == null) return null;
    final path = dir.absolute.path;
    return db._run(
      (ledger) => ledger.archiveDocuments(path, retention, protect),
    );
  }

  /// Purpose: Apply a validated backup or ZIP without touching frozen legacy documents.
  /// Inputs: Owner and selected files. Returns: True when handled by the replica.
  /// Side effects: Creates protection and commits in one revision, pausing publication for restore.
  /// Notes: An unresolved outgoing batch or conflict requires reconciliation first.
  Future<bool> replace(
    Directory dir,
    Map<String, String> files,
    Map<String, Uint8List> images, {
    required bool restore,
  }) => _exclusive(() async {
    final db = await _current(dir);
    if (db == null) return false;
    final status = await db.status();
    if (status.publishing || status.conflicts != 0 || db._exclusive) {
      throw StateError('Resolve sync before replacing data');
    }
    if (files.isEmpty && images.isEmpty) {
      throw const FormatException('Empty selection');
    }
    if (status.revision > 0) await archive(dir, 0, protect: true);
    await _save(
      db,
      files,
      images,
      status.revision,
      restore ? 'restore' : 'import',
    );
    _refreshImages = true;
    _changed = true;
    return true;
  });

  /// Purpose: Allow publishing after explicit restore review.
  /// Inputs: Reviewed revision. Returns: Completion. Side effects: Clears only the durable pause.
  /// Notes: Automatic synchronization is a separate user preference.
  Future<void> approveRestore(int revision) async {
    final db = (await _current())!;
    await db._run<void>((ledger) {
      if (ledger.revision != revision) throw StateError('Stale revision');
      ledger.set('paused', '0');
    });
    state.value = await db.status();
  }

  /// Purpose: Notify existing app reload hooks once after a remote apply.
  /// Inputs: None. Returns: Previous flag. Side effects: Consumes the flag. Notes: Independent of v1.
  bool consumeChanged() {
    final changed = _changed;
    _changed = false;
    return changed;
  }

  /// Purpose: Cancel a request when the app stops or the endpoint changes.
  /// Inputs: None. Returns: None. Side effects: Aborts active HTTP. Notes: Preserves the outbox.
  void cancel() => _sync?._active?.cancel();

  /// Purpose: Reject silent credential or dataset redirection.
  /// Inputs: Candidate endpoint. Returns: Whether the binding permits this configuration.
  /// Side effects: Reads local identity only. Notes: A password refresh is allowed.
  Future<bool> accepts(WebDAVConfig config) async {
    final db = await _current();
    if (db == null) return true;
    if (!config.isConfigured) return false;
    final endpoint = _endpoint(config);
    return db._run((ledger) => ledger.get('endpoint') == endpoint);
  }

  /// Purpose: Run a manual or scheduled incremental sync with the same checked session.
  /// Inputs: Active configuration and consent check. Returns: Sanitized scheduler outcome.
  /// Side effects: May transfer immutable objects and apply remote commits.
  /// Notes: Never initializes automatically or falls back to file sync.
  Future<AutoSyncResult> synchronize(
    WebDAVConfig config, {
    required Future<bool> Function() authorized,
  }) async {
    try {
      final dir = await storage.getAppDir();
      final db = (await _current(dir))!;
      if (!await accepts(config) || !await authorized()) {
        throw StateError('Unapproved target');
      }
      final run = await SyncOperationCoordinator.forDirectory(dir)
          .tryRunExclusive<AutoSyncResult>(SyncOperationKind.sync, (
            token,
          ) async {
            final before = await db.status();
            if (before.paused) throw StateError('Restore awaits review');
            if (_sync == null || _sync!.config.password != config.password) {
              _sync = ReplicaSync(
                db,
                config,
                authorized: authorized,
                client: client,
              );
            }
            token.addListener(cancel);
            try {
              token.throwIfCancelled();
              final after = await _sync!.sync();
              return AutoSyncResult(
                success: true,
                hasConflicts: after.conflicts > 0,
              );
            } finally {
              token.removeListener(cancel);
              final after = await db.status();
              state.value = after;
              if (after.revision != before.revision) {
                _changed = true;
                _refreshImages = true;
                await db._projectSince(before.revision);
                _refreshImages = false;
              }
            }
          });
      return run.value ?? const AutoSyncResult(success: false, error: 'busy');
    } catch (error) {
      final category = error is ReplicaHttpException
          ? classifyHttpStatus(error.status)
          : error is SyncCancelledException
          ? SyncErrorCategory.cancelled
          : error is FormatException ||
                error is StateError ||
                error is UnsupportedError
          ? SyncErrorCategory.invalidData
          : classifyNetworkError(error);
      return AutoSyncResult(
        success: false,
        error: category.name,
        errorCategory: category,
        retryAfter: error is ReplicaHttpException ? error.retryAfter : null,
        hasUncertainWrites: state.value?.publishing ?? false,
      );
    }
  }

  /// Purpose: Release the exclusive database before a controlled shutdown.
  /// Inputs: None. Returns: Completion. Side effects: Closes the worker and resets session state.
  /// Notes: A later access reopens the same durable replica.
  Future<void> close() async {
    await _transactions.idle;
    await _exclusive(() async {
      await _opening;
      await _db?.close();
      _db = null;
      _directory = null;
      _sync = null;
      _changed = false;
      _refreshImages = false;
      state.value = null;
    });
  }
}

final class _DocumentBatch {
  bool open = true;
  final files = <String, String>{};
}
