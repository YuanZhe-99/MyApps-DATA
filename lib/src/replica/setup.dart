part of 'replica.dart';

enum ReplicaSource { local, legacyCloud, registered }

/// A safe, localized explanation for an interrupted setup operation.
enum ReplicaSetupIssue {
  busy,
  legacyConflict,
  legacyUncertain,
  localChanged,
  remoteChanged,
  connectionChanged,
  legacyBusy,
  legacyEmpty,
}

/// The point at which a new candidate can have external side effects.
enum ReplicaSetupPhase { verifying, publishing, installing }

/// No record keys, file paths, credentials or response text cross this boundary.
final class ReplicaSetupException extends StateError {
  /// Purpose: Report a recoverable activation condition.
  /// Inputs: Fixed reason and optional registered module ID.
  /// Returns: State error. Side effects: None. Notes: Never pass an object ID.
  ReplicaSetupException(this.issue, {this.module}) : super(issue.name);
  final ReplicaSetupIssue issue;
  final String? module;
}

/// Purpose: Surface legacy blockers before staging and recheck them at commit.
/// Inputs: Current app directory. Returns: Completion if the old session is safe.
/// Side effects: Reads local journal files only. Notes: Never clears pending work.
Future<void> _checkLegacy(Directory dir) async {
  const journal = SyncJournalStore();
  if ((await journal.readJournal(dir))?.hasUncertainWrites == true) {
    throw ReplicaSetupException(ReplicaSetupIssue.legacyUncertain);
  }
  if ((await journal.readPendingConflicts(dir)).isNotEmpty) {
    throw ReplicaSetupException(ReplicaSetupIssue.legacyConflict);
  }
}

/// Local and remote values are displayed to this device only.
typedef ReplicaReview = ({
  int revision,
  Map<ReplicaKey, ReplicaConflict> entries,
});

/// Purpose: Compare a complete local data set to a candidate without treating absence as deletion.
/// Inputs: Immutable local and candidate snapshots. Returns: User-visible differences.
/// Side effects: None. Notes: Collection indexes are derived from selected rows.
ReplicaReview _compare(ReplicaSnapshot local, ReplicaSnapshot target) {
  final entries = <ReplicaKey, ReplicaConflict>{};
  for (final key in {...local.rows.keys, ...target.rows.keys}) {
    final a = local.rows[key], b = target.rows[key];
    if (canonicalJsonEncode(a) == canonicalJsonEncode(b)) continue;
    if (key.id == 'header' &&
        key.module != _images &&
        canonicalJsonEncode(a?['fields'] ?? {}) ==
            canonicalJsonEncode(b?['fields'] ?? {}) &&
        (a == null || b == null || _compatibleOrder(null, a, b))) {
      continue;
    }
    entries[key] = (ancestor: null, local: a, remote: b);
  }
  return (revision: target.revision, entries: Map.unmodifiable(entries));
}

/// Purpose: Check the original files again after an asynchronous review.
/// Inputs: Source root, fingerprints of the reviewed modules and image metadata.
/// Returns: Completion. Side effects: Reads local files on a worker.
/// Notes: Compare original documents without invoking UI-dependent host code in another isolate.
Future<void> _unchanged(
  Directory dir,
  Map<String, ({String module, String? hash})> documents,
  Map<String, String> images,
) => Isolate.run(() {
  for (final entry in documents.entries) {
    final file = File(p.join(dir.path, entry.key));
    final before = entry.value.hash;
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (before == null && type == FileSystemEntityType.notFound) continue;
    if (before == null ||
        type != FileSystemEntityType.file ||
        sha256Hex(canonicalJsonEncode(jsonDecode(file.readAsStringSync()))) !=
            before) {
      throw ReplicaSetupException(
        ReplicaSetupIssue.localChanged,
        module: entry.value.module,
      );
    }
  }
  if (images.isNotEmpty &&
      FileSystemEntity.isLinkSync(p.join(dir.path, 'images'))) {
    throw ReplicaSetupException(
      ReplicaSetupIssue.localChanged,
      module: _images,
    );
  }
  for (final e in images.entries) {
    try {
      _verified(File(p.join(dir.path, 'images', e.key)), e.value);
    } on FormatException {
      throw ReplicaSetupException(
        ReplicaSetupIssue.localChanged,
        module: _images,
      );
    }
  }
});

extension ReplicaActivation on ReplicaWorkspace {
  /// Purpose: Discover the owner and check conditional writes before choosing data.
  /// Inputs: Consented endpoint. Returns: Existing dataset ID, or null when genuinely absent.
  /// Side effects: Reads ROOT and probes only the application's v2 directory.
  /// Notes: No old cloud request or data publication occurs.
  Future<String?> inspect(
    WebDAVConfig config, {
    required Future<bool> Function() authorized,
  }) async {
    if (!await authorized()) throw StateError('Consent required');
    final httpClient = client ?? http.Client();
    try {
      final dav = _Dav(config, httpClient, SyncCancellationToken());
      final registration = await dav.request(
        'GET',
        'ROOT.json',
        accept: const {200, 404},
      );
      if (registration.status == 200) {
        return _identity(_decode(utf8.decode(registration.bytes))!, appId);
      }
      if (await enabled()) throw StateError('Bound registration missing');
      if (config.remotePath.split('/').any((s) => s.isNotEmpty)) {
        await dav.mkdir(null);
      }
      await dav.mkdir('');
      await dav.probe();
      _probe = (
        endpoint: dav.endpoint,
        until: DateTime.now().add(const Duration(minutes: 5)),
      );
      return null;
    } finally {
      if (client == null) httpClient.close();
    }
  }

  /// Purpose: Stage a validated local snapshot and optional remote candidate for explicit review.
  /// Inputs: Endpoint, chosen source, expected registration and authorization check.
  /// Returns: An isolated candidate. Side effects: Reads data into private temporary databases.
  /// Notes: The caller must dispose the candidate even when a dialog is cancelled.
  Future<ReplicaSetup> prepare(
    WebDAVConfig config,
    ReplicaSource source, {
    String? dataset,
    required Future<bool> Function() authorized,
  }) async {
    if (!await authorized() || await enabled()) {
      throw StateError('Activation unavailable');
    }
    if ((source == ReplicaSource.registered) != (dataset != null)) {
      throw StateError('Invalid source selection');
    }
    final dir = await storage.getAppDir();
    await _checkLegacy(dir);
    final root = ReplicaWorkspace._active(dir).parent;
    if (root.path.startsWith(r'\\') || FileSystemEntity.isLinkSync(root.path)) {
      throw StateError('Local storage required');
    }
    await root.create(recursive: true);
    final staging = await root.createTemp('candidate-');
    final setup = ReplicaSetup._(
      this,
      dir,
      staging,
      config,
      source,
      dataset,
      authorized,
    );
    try {
      await setup._prepare();
      return setup;
    } catch (_) {
      await setup.dispose();
      rethrow;
    }
  }

  /// Purpose: Load the outstanding decisions at one durable revision.
  /// Inputs: None. Returns: Each competing value and its common ancestor.
  /// Side effects: Reads local SQLite only. Notes: Never resolves by timestamp.
  Future<ReplicaReview> review() async => (await _current())!.conflicts();

  /// Purpose: Resolve all displayed conflicts as one reviewed revision.
  /// Inputs: Reviewed snapshot and keys chosen from this device. Returns: Completion.
  /// Side effects: Stages the merged changes for the next conditional sync.
  /// Notes: A stale review or missing decision aborts the transaction.
  Future<void> resolveReview(ReplicaReview review, Set<ReplicaKey> local) =>
      _exclusive(() async {
        final db = (await _current())!;
        if (db._exclusive) throw StateError('Sync in progress');
        final latest = await db.conflicts();
        if (latest.revision != review.revision ||
            latest.entries.isEmpty ||
            latest.entries.length != review.entries.length ||
            !latest.entries.keys.toSet().containsAll(review.entries.keys) ||
            !latest.entries.keys.toSet().containsAll(local)) {
          throw StateError('Stale review');
        }
        final choices = {
          for (final e in latest.entries.entries)
            e.key: local.contains(e.key) ? e.value.local : e.value.remote,
        };
        final other = {
          for (final e in latest.entries.entries)
            e.key: local.contains(e.key) ? e.value.remote : e.value.local,
        };
        final expected = latest.revision;
        final rev = await db._reviewRows(choices, other, expected);
        _refreshImages = true;
        await assets();
        state.value = await db.status();
        _changed = true;
        _changes.add(rev);
      });
}

/// No live data is replaced before [activate] succeeds.
final class ReplicaSetup {
  ReplicaSetup._(
    this._workspace,
    this._dir,
    this._staging,
    this.config,
    this.source,
    this.dataset,
    this._authorized,
  );
  final ReplicaWorkspace _workspace;
  final Directory _dir, _staging;
  final WebDAVConfig config;
  final ReplicaSource source;
  final String? dataset;
  final Future<bool> Function() _authorized;
  Replica? _local, _target;
  late final ReplicaSnapshot _original;
  final _documents = <String, ({String module, String? hash})>{};
  final _imagesByName = <String, String>{};
  ReplicaSetupPhase _phase = ReplicaSetupPhase.verifying;

  /// Purpose: Indicate whether registration may need reconciliation.
  /// Inputs: None. Returns: Last activation stage. Side effects: None.
  /// Notes: Publication may succeed even if a network reply was lost.
  ReplicaSetupPhase get phase => _phase;
  late final ReplicaReview review;
  late final Map<String, int> counts;
  late final ReplicaSync _transport;
  late final int _remoteRevision;
  bool _used = false;
  bool _disposed = false;

  Future<Replica> _open(String name) async {
    final replica = await Replica.open(
      Directory(p.join(_staging.path, name)),
      appId: _workspace.appId,
    );
    try {
      await ReplicaWorkspace._bindCodec(replica, _workspace.codec);
      return replica;
    } catch (_) {
      await replica.close();
      rethrow;
    }
  }

  /// Purpose: Capture validated local fingerprints and prepare the selected view.
  /// Inputs: None. Returns: Completion. Side effects: Writes only the private candidate.
  /// Notes: Fingerprints are taken from the reviewed snapshot before user interaction.
  Future<void> _prepare() async {
    final codec = _workspace.codec;
    final local = _local = await _open('local');
    await codec.fromDirectory(local, _dir, allowEmpty: true);
    _original = await local.snapshot();
    for (final module in codec.registry.modules) {
      final text = codec.document(module.moduleId, _original.rows);
      _documents[module.fileName] = (
        module: module.moduleId,
        hash: text == null
            ? null
            : sha256Hex(canonicalJsonEncode(jsonDecode(text))),
      );
    }
    for (final e in _original.rows.entries) {
      if (e.key.module == _images) {
        _imagesByName[e.key.id] = e.value['sha256'] as String;
      }
    }
    final target = _target = source == ReplicaSource.local
        ? local
        : await _open('target');
    _transport = ReplicaSync(
      target,
      config,
      authorized: _authorized,
      client: _workspace.client,
    );
    final checked = _workspace._probe;
    if (checked != null && checked.endpoint == _endpoint(config)) {
      _transport._probedUntil = checked.until;
    }
    if (source != ReplicaSource.registered &&
        await _transport.discover() != dataset) {
      throw ReplicaSetupException(ReplicaSetupIssue.remoteChanged);
    }
    if (source == ReplicaSource.registered) {
      await _transport.sync(pullOnly: true, expectedDataset: dataset);
    } else if (source == ReplicaSource.legacyCloud) {
      await codec.fromLegacyCloud(
        target,
        config,
        authorized: _authorized,
        client: _workspace.client,
      );
    }
    final candidate = await target.snapshot();
    _remoteRevision = (await target.status()).remoteRevision;
    counts = {
      for (final name in codec.layout.keys)
        name:
            candidate.rows.keys
                .where(
                  (k) =>
                      k.module == name &&
                      (k.id != 'header' || codec.layout[name]!.isEmpty),
                )
                .length +
            _inlineCount(codec, name, candidate),
    };
    review = _compare(_original, candidate);
  }

  /// Purpose: Include every item in a list retained inside the document header.
  /// Inputs: Declared repeatable fields, module and preview snapshot.
  /// Returns: Additional visible record count. Side effects: None.
  /// Notes: Lists with unique keys are counted from their regular rows.
  static int _inlineCount(
    ReplicaMigration codec,
    String module,
    ReplicaSnapshot snapshot,
  ) {
    final fields =
        snapshot.rows[(module: module, id: 'header')]?['fields']
            as ReplicaValue?;
    var count = 0;
    for (final (name, field) in codec.inlineOnDuplicate) {
      if (name != module) continue;
      final items = fields?[field];
      if (items is List) count += items.length;
    }
    return count;
  }

  /// Purpose: Commit only the selected local differences then atomically switch stores.
  /// Inputs: Explicit local selections and an optional progress callback. Returns: Durable activation status.
  /// Side effects: May register a new dataset, suspends legacy automatic sync and renames a checked directory.
  /// Notes: Concurrent registration, stale preview and interrupted writes leave v1 authoritative.
  Future<ReplicaStatus> activate({
    Set<ReplicaKey> keepLocal = const {},
    void Function(ReplicaSetupPhase)? onPhase,
  }) async {
    if (_used ||
        _disposed ||
        !review.entries.keys.toSet().containsAll(keepLocal)) {
      throw StateError('Invalid activation');
    }
    final target = _target!;
    final workspace = _workspace;
    final coord = SyncOperationCoordinator.forDirectory(_dir);
    final result = await coord.tryRunExclusive<ReplicaStatus>(
      SyncOperationKind.storageMigration,
      (token) => workspace._exclusive(() async {
        _used = true;
        onPhase?.call(_phase);
        if (!await _authorized() ||
            await workspace.enabled() ||
            !p.equals(
              (await workspace.storage.getAppDir()).absolute.path,
              _dir.absolute.path,
            )) {
          throw ReplicaSetupException(ReplicaSetupIssue.connectionChanged);
        }
        await _checkLegacy(_dir);
        await _unchanged(_dir, _documents, _imagesByName);
        if (source == ReplicaSource.registered) {
          final latest = await _transport.sync(
            pullOnly: true,
            expectedDataset: dataset,
          );
          if (latest.remoteRevision != _remoteRevision) {
            throw ReplicaSetupException(ReplicaSetupIssue.remoteChanged);
          }
        }
        if (keepLocal.isNotEmpty) {
          final choices = {for (final k in keepLocal) k: _original.rows[k]};
          final alternatives = ReplicaChanges.of(_original.rows);
          final candidate = await target.snapshot();
          final merged = ReplicaChanges.of(candidate.rows)..addAll(choices);
          _repairOrder(workspace.codec, merged, alternatives);
          final needed = <String>{};
          for (final m in workspace.codec.registry.modules) {
            if (m.referencedImages == null) continue;
            final text = workspace.codec.document(m.moduleId, merged);
            if (text != null) needed.addAll(m.referencedImages!(text));
          }
          for (final name in needed) {
            final k = Replica.imageKey(name);
            if (_original.rows.containsKey(k) &&
                (keepLocal.contains(k) || candidate.rows[k] == null)) {
              await target.stageImage((await _local!.readImage(k.id))!);
            }
          }
          final expected = review.revision;
          await target._reviewRows(choices, alternatives, expected);
        }
        await target._run((db) => db.projectImages());
        token.throwIfCancelled();
        if (source != ReplicaSource.registered) {
          _phase = ReplicaSetupPhase.publishing;
          onPhase?.call(_phase);
          await _transport.sync(initialize: true, createOnly: true);
        }
        final status = await target.status();
        if (status.dataset == null ||
            status.publishing ||
            status.conflicts != 0) {
          throw StateError('Incomplete registration');
        }
        _phase = ReplicaSetupPhase.installing;
        onPhase?.call(_phase);
        final destination = ReplicaWorkspace._active(_dir);
        final sourceDir = Directory(
          p.join(
            _staging.path,
            source == ReplicaSource.local ? 'local' : 'target',
          ),
        );
        final legacy = File(p.join(_dir.path, 'webdav_config.json'));
        final inactive = config.copyWith(autoSync: false);
        await atomicWriteString(
          File(p.join(sourceDir.path, 'webdav_config.json')),
          jsonEncode(inactive.toJson()),
        );
        await _unchanged(_dir, _documents, _imagesByName);
        if (await legacy.exists()) {
          final old = jsonDecode(await legacy.readAsString()) as ReplicaValue;
          if (old['autoSync'] == true) {
            old['autoSync'] = false;
            await atomicWriteString(legacy, jsonEncode(old));
          }
        }
        token.throwIfCancelled();
        await target.close();
        if (await destination.exists()) throw StateError('Already activated');
        await sourceDir.rename(destination.path);
        workspace._changed = true;
        final active = (await workspace._current(_dir))!;
        return active.status();
      }),
    );
    if (!result.acquired) {
      throw ReplicaSetupException(ReplicaSetupIssue.busy);
    }
    return result.value!;
  }

  /// Purpose: Release a private preview or failed candidate.
  /// Inputs: None. Returns: Completion. Side effects: Removes only the session's staging directory.
  /// Notes: An activated database has already moved outside this directory.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _target?.close();
    if (!identical(_target, _local)) await _local?.close();
    if (await _staging.exists()) await _staging.delete(recursive: true);
  }
}
