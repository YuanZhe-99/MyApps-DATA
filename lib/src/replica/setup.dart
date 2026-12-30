part of 'replica.dart';

enum ReplicaSource { local, legacyCloud, registered }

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
/// Inputs: Source root, registered layouts and reviewed rows. Returns: Completion.
/// Side effects: Reads registered files and verifies images. Notes: Changed sources abort activation.
Future<void> _unchanged(
  Directory dir,
  ReplicaMigration codec,
  ReplicaSnapshot snapshot,
) => Isolate.run(() {
  for (final module in codec.registry.modules) {
    final file = File(p.join(dir.path, module.fileName));
    final before = codec.document(module.moduleId, snapshot.rows);
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (before == null && type == FileSystemEntityType.notFound) continue;
    if (before == null ||
        type != FileSystemEntityType.file ||
        canonicalJsonEncode(jsonDecode(file.readAsStringSync())) !=
            canonicalJsonEncode(jsonDecode(before))) {
      throw StateError('Source changed during review');
    }
  }
  for (final e in snapshot.rows.entries.where((e) => e.key.module == _images)) {
    _verified(
      File(p.join(dir.path, 'images', e.key.id)),
      e.value['sha256'] as String,
    );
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

  Future<void> _prepare() async {
    final codec = _workspace.codec;
    final local = _local = await _open('local');
    await codec.fromDirectory(local, _dir, allowEmpty: true);
    _original = await local.snapshot();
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
      _workspace._probe = null;
    }
    if (source != ReplicaSource.registered &&
        await _transport.discover() != dataset) {
      throw StateError('Registration changed');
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
        name: candidate.rows.keys
            .where(
              (k) =>
                  k.module == name &&
                  (k.id != 'header' || codec.layout[name]!.isEmpty),
            )
            .length,
    };
    review = _compare(_original, candidate);
  }

  /// Purpose: Commit only the selected local differences then atomically switch stores.
  /// Inputs: Explicit local selections. Returns: Durable activation status.
  /// Side effects: May register a new dataset, suspends legacy automatic sync and renames a checked directory.
  /// Notes: Concurrent registration, stale preview and interrupted writes leave v1 authoritative.
  Future<ReplicaStatus> activate({Set<ReplicaKey> keepLocal = const {}}) async {
    if (_used || !review.entries.keys.toSet().containsAll(keepLocal)) {
      throw StateError('Invalid activation');
    }
    _used = true;
    final target = _target!;
    final workspace = _workspace;
    final coord = SyncOperationCoordinator.forDirectory(_dir);
    final result = await coord.tryRunExclusive<ReplicaStatus>(
      SyncOperationKind.storageMigration,
      (token) => workspace._exclusive(() async {
        if (!await _authorized() ||
            await workspace.enabled() ||
            !p.equals(
              (await workspace.storage.getAppDir()).absolute.path,
              _dir.absolute.path,
            )) {
          throw StateError('Activation no longer valid');
        }
        const journal = SyncJournalStore();
        if ((await journal.readJournal(_dir))?.hasUncertainWrites == true ||
            (await journal.readPendingConflicts(_dir)).isNotEmpty) {
          throw StateError('Review previous sync first');
        }
        await _unchanged(_dir, workspace.codec, _original);
        if (source == ReplicaSource.registered) {
          final latest = await _transport.sync(
            pullOnly: true,
            expectedDataset: dataset,
          );
          if (latest.remoteRevision != _remoteRevision) {
            throw StateError('Remote changed during review');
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
          await _transport.sync(initialize: true, createOnly: true);
        }
        final status = await target.status();
        if (status.dataset == null ||
            status.publishing ||
            status.conflicts != 0) {
          throw StateError('Incomplete registration');
        }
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
        await _unchanged(_dir, workspace.codec, _original);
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
      throw StateError('Another operation is still running');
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
