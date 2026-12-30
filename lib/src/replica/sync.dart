part of 'replica.dart';

typedef _Batch = ({ReplicaValue header, Uint8List payload});
typedef _Cursor = ({
  ReplicaStatus status,
  String writer,
  String? tag,
  ReplicaValue? head,
  _Batch? outgoing,
});

/// Purpose: Reject descriptors from foreign or unsupported datasets.
/// Inputs: Decoded descriptor and expected application.
/// Returns: Validated dataset UUID.
/// Side effects: None.
/// Notes: Remote text is never resolved as an unrestricted URL.
String _identity(ReplicaValue doc, String app) {
  final id = doc['dataset'] as String;
  if (doc['format'] != 2 ||
      doc['app'] != app ||
      !RegExp(
        r'^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$',
      ).hasMatch(id)) {
    throw const FormatException('Wrong application, dataset or protocol');
  }
  return id;
}

/// Purpose: Check the segment index before accepting progress or fetching content.
/// Inputs: Application, dataset and manifest.
/// Returns: Ordered checkpoint and delta digests.
/// Side effects: None.
/// Notes: The first digest always refers to a full checkpoint.
List<String> _segments(String app, String id, ReplicaValue head) {
  final segments = (head['segments'] as List).cast<String>();
  final receipts = head['receipts'] as ReplicaValue;
  if (_identity(head, app) != id ||
      segments.isEmpty ||
      segments.length > 32 ||
      (head['revision'] as int) < segments.length ||
      !segments.every(_digestPattern.hasMatch) ||
      !receipts.values.every(
        (v) => v is String && _digestPattern.hasMatch(v),
      ) ||
      !receipts.containsValue(segments.last)) {
    throw const FormatException('Invalid remote manifest');
  }
  return segments;
}

/// Purpose: Encode small version descriptors for the wire.
/// Inputs: JSON metadata.
/// Returns: Bounded UTF-8 bytes.
/// Side effects: None.
/// Notes: The read and write limits match.
Uint8List _descriptor(ReplicaValue value) {
  final bytes = utf8.encode(const JsonEncoder.withIndent('  ').convert(value));
  if (bytes.length > 262144) throw const FormatException('Manifest too large');
  return bytes;
}

/// Persistent publication state. The only change to base values is an observed publication.
extension _Publication on _Ledger {
  /// Purpose: Load a crash-safe cursor and optional frozen upload.
  /// Inputs: Resolved endpoint identity.
  /// Returns: Current publication state.
  /// Side effects: None.
  /// Notes: Unknown outcomes cannot be redirected to another account.
  _Cursor cursor(String endpoint) {
    final state = status();
    if (state.paused) throw StateError('Restore awaiting review');
    final existing = get('endpoint');
    if (existing != null && existing != endpoint) {
      throw StateError('Different sync target');
    }
    final row = db.select('SELECT header,payload FROM outgoing').firstOrNull;
    return (
      status: state,
      writer: get('writer')!,
      tag: get('etag'),
      head: _decode(get('head')),
      outgoing: row == null
          ? null
          : (
              header: _decode(row['header'])!,
              payload: row['payload'] as Uint8List,
            ),
    );
  }

  /// Purpose: Persist exactly the bytes covered by the next publication.
  /// Inputs: Target fingerprint, scoped dataset and previous validator.
  /// Returns: A replayable upload or null if there are no eligible changes.
  /// Side effects: Freezes the batch before remote writes.
  /// Notes: Checkpoints are built from acknowledged rows plus this publication.
  _Batch? freeze(String endpoint, String id, String? etag) => transaction(() {
    final view = cursor(endpoint);
    if (view.outgoing != null) return view.outgoing;
    final previous = view.head;
    if (view.status.conflicts != 0) return null;
    if (previous != null && view.status.pending == 0) return null;
    if (previous != null && (etag == null || view.status.dataset != id)) {
      throw StateError('Missing publication precondition');
    }
    final revision = view.status.remoteRevision + 1;
    final segments = previous == null
        ? <String>[]
        : _segments(app, id, previous);
    final checkpoint = segments.isEmpty || segments.length >= 32;
    final values = <ReplicaKey, String?>{};
    final images = <String>{};
    for (final row in db.select(
      'SELECT * FROM items ${checkpoint ? '' : 'WHERE dirty=1'} ORDER BY module,id',
    )) {
      final key = _key(row);
      values[key] = row['value'] as String?;
      if (key.module == _images && row['dirty'] == 1 && row['value'] != null) {
        images.add(_decode(row['value'])!['sha256'] as String);
      }
    }
    final bytes = _pack(
      app,
      id,
      checkpoint ? null : revision - 1,
      revision,
      values,
    );
    final hash = sha256BytesHex(bytes);
    final head = <String, Object?>{
      'format': 2,
      'app': app,
      'dataset': id,
      'revision': revision,
      'segments': [if (!checkpoint) ...segments, hash],
      'receipts': {
        ...?previous?['receipts'] as ReplicaValue?,
        view.writer: hash,
      },
    };
    _descriptor(head);
    final header = <String, Object?>{
      'head': head,
      'match': etag,
      'images': images.toList(),
    };
    db.execute('INSERT INTO outgoing VALUES(1,?,?)', [
      jsonEncode(header),
      bytes,
    ]);
    set('endpoint', endpoint);
    return (header: header, payload: bytes);
  });

  /// Purpose: Advance the base and the cursor in one transaction.
  /// Inputs: Endpoint, observed head, validator and either incoming records or a frozen receipt.
  /// Returns: Number of changed local records.
  /// Side effects: Persists conflicts, revisions, binding and acknowledgements together.
  /// Notes: Never copies sent values over edits made after the batch was frozen.
  int accept(
    String endpoint,
    ReplicaValue head,
    String? tag,
    _Rows? incoming,
  ) => transaction(() {
    final view = cursor(endpoint);
    final id = _identity(head, app);
    final remoteRev = head['revision'] as int;
    final joining = view.status.dataset == null;
    final sent = incoming == null;
    if ((!joining && id != view.status.dataset) ||
        remoteRev <= view.status.remoteRevision) {
      throw StateError('Invalid remote progression');
    }
    final delta = <ReplicaKey, String?>{};
    if (sent) {
      final outgoing = view.outgoing!;
      if (canonicalJsonEncode(outgoing.header['head']) !=
              canonicalJsonEncode(head) ||
          (head['receipts'] as ReplicaValue)[view.writer] !=
              sha256BytesHex(outgoing.payload)) {
        throw StateError('Unverified acknowledgement');
      }
      final snapshot = (head['segments'] as List).length == 1;
      final frozen = _unpack(
        outgoing.payload,
        app,
        id,
        snapshot ? null : remoteRev - 1,
      );
      for (final e in frozen.rows.entries) {
        db.execute('UPDATE items SET base=? WHERE module=? AND id=?', [
          e.value,
          e.key.module,
          e.key.id,
        ]);
      }
    } else {
      // A device joining an existing dataset must review even local-only records.
      if (joining) {
        for (final local in db.select(
          'SELECT module,id FROM items WHERE value IS NOT NULL',
        )) {
          incoming.putIfAbsent(_key(local), () => null);
        }
      }
      // A checkpoint retains tombstones. A missing key cannot silently remove
      // or resurrect data on a device that was offline during compaction.
      final firstRevision = remoteRev - (head['segments'] as List).length + 1;
      if (!joining && view.status.remoteRevision < firstRevision) {
        for (final key in db.select(
          'SELECT module,id FROM items WHERE base IS NOT NULL',
        )) {
          if (!incoming.containsKey(_key(key))) {
            throw const FormatException('Incomplete remote checkpoint');
          }
        }
      }
      if (codec != null) verifyIncoming(incoming);
      final removals = <String, int>{};
      for (final entry in incoming.entries) {
        if (entry.value == null && row(entry.key)?['base'] != null) {
          removals.update(entry.key.module, (n) => n + 1, ifAbsent: () => 1);
        }
      }
      final protected = <String>{};
      for (final entry in removals.entries) {
        if (entry.value < 20) continue;
        final total =
            db
                    .select(
                      'SELECT count(*) FROM items WHERE module=? AND base IS NOT NULL',
                      [entry.key],
                    )
                    .single
                    .values
                    .first
                as int;
        if (entry.value * 5 >= total * 4) protected.add(entry.key);
      }
      final domain = codec != null && !joining
          ? mergeConcurrent(incoming, protected)
          : const <ReplicaKey, String?>{};
      for (final key in domain.keys) {
        incoming.putIfAbsent(key, () => row(key)?['base'] as String?);
      }
      for (final e in incoming.entries) {
        final key = e.key;
        final old = row(key);
        final value = old?['value'] as String?;
        final base = old?['base'] as String?;
        final remote = e.value;
        final wasConflicted = old?['conflict'] == 1;
        if (!joining && base == remote && !domain.containsKey(key)) continue;
        final requiresReview = remote == null && protected.contains(key.module);
        final diverged =
            !domain.containsKey(key) &&
            (value != base || wasConflicted || requiresReview) &&
            value != remote;
        final next = domain.containsKey(key)
            ? domain[key]
            : diverged
            ? value
            : remote;
        final ancestor = wasConflicted ? old!['ancestor'] : base;
        db.execute(
          'INSERT OR REPLACE INTO items(module,id,value,base,conflict,ancestor) VALUES(?,?,?,?,?,?)',
          [
            key.module,
            key.id,
            next,
            remote,
            diverged ? 1 : 0,
            diverged ? ancestor : null,
          ],
        );
        if (next != value || diverged || wasConflicted) delta[key] = next;
      }
      if (codec != null) reconcileDocuments(delta);
      record('remote', delta);
    }
    db.execute('DELETE FROM outgoing');
    set('endpoint', endpoint);
    set('dataset', id);
    set('remoteRev', '$remoteRev');
    set('head', jsonEncode(head));
    if (tag == null) {
      db.execute("DELETE FROM meta WHERE name='etag'");
    } else {
      set('etag', tag);
    }
    return delta.length;
  });
}

/// Serialization helpers keep socket and UI objects outside isolate messages.
extension _ReplicaTransport on Replica {
  /// Purpose: Read a durable sync cursor.
  /// Inputs: Endpoint identity.
  /// Returns: Verified binding and current progress.
  /// Side effects: None.
  /// Notes: Worker handles are never sent back to the main isolate.
  Future<_Cursor> _cursor(String endpoint) => _run((db) => db.cursor(endpoint));

  /// Purpose: Materialize or resume an immutable batch.
  /// Inputs: Bound endpoint, dataset and validator.
  /// Returns: Pending publication, if any.
  /// Side effects: Persists exact upload bytes.
  /// Notes: Changes after this point remain independently pending.
  Future<_Batch?> _freeze(String endpoint, String id, String? tag) =>
      _run((db) => db.freeze(endpoint, id, tag));

  /// Purpose: Apply a verified transition on the writer.
  /// Inputs: Endpoint, observed manifest, ETag and optional remote delta.
  /// Returns: Count of local changes.
  /// Side effects: Updates the database transactionally.
  /// Notes: Null delta confirms a previously staged batch.
  Future<int> _accept(
    String endpoint,
    ReplicaValue head,
    String? tag,
    _Rows? rows,
  ) => _run((db) => db.accept(endpoint, head, tag, rows));

  /// Purpose: Check local content before deciding whether to transfer it.
  /// Inputs: Expected digest.
  /// Returns: Verified bytes or null when missing.
  /// Side effects: Reads the local object store.
  /// Notes: Untrusted names are checked before file access.
  Future<Uint8List?> _blob(String hash) => _run((db) {
    if (!_digestPattern.hasMatch(hash)) {
      throw const FormatException('Invalid blob id');
    }
    final file = File(p.join(db.path, 'blobs', hash));
    return file.existsSync() ? _verified(file, hash) : null;
  });

  /// Purpose: Decode large compressed payloads off the UI isolate.
  /// Inputs: Verified bytes and expected ancestry.
  /// Returns: Validated record delta.
  /// Side effects: None.
  /// Notes: Revisions must be contiguous after the checkpoint.
  Future<_Rows> _inflate(Uint8List bytes, String id, int? parent, int rev) =>
      _run((db) {
        final decoded = _unpack(bytes, db.app, id, parent);
        if (decoded.revision != rev) {
          throw const FormatException('Unexpected revision');
        }
        return decoded.rows;
      });
}

/// Explicit, conditional, application-scoped WebDAV publication.
final class ReplicaSync {
  /// Purpose: Configure a session without opening network connections.
  /// Inputs: Replica, endpoint, device-local consent callback and optional test client.
  /// Returns: A sync controller.
  /// Side effects: None until [sync] or [probe].
  /// Notes: The caller owns an injected client and must supply the current consent gate.
  ReplicaSync(
    this.replica,
    this.config, {
    required this.authorized,
    http.Client? client,
  }) : _client = client;
  final Replica replica;
  final WebDAVConfig config;
  final Future<bool> Function() authorized;
  final http.Client? _client;
  SyncCancellationToken? _active;
  String? _checkedDataset;
  DateTime? _probedUntil;

  /// Purpose: Bind automatic sync to durable local commits and app lifecycle.
  /// Inputs: A live preference gate and optional network recovery events.
  /// Returns: A stopped scheduler controlled by the application.
  /// Side effects: Only after start, checks an existing binding and publishes eligible changes.
  /// Notes: Never creates a dataset automatically or persists protocol state under the old root.
  AutoSyncScheduler scheduler({
    required Future<bool> Function() enabled,
    Stream<bool>? connectivity,
  }) {
    var changed = false;
    return AutoSyncScheduler(
      localChanges: replica._commits.stream,
      minimumInterval: const Duration(minutes: 1),
      connectivityStream: connectivity,
      retryBackoffSteps: const [
        Duration(seconds: 30),
        Duration(minutes: 2),
        Duration(minutes: 5),
        Duration(minutes: 15),
      ],
      isAutoSyncActive: () async {
        if (!await enabled()) return false;
        final state = await replica.status();
        return !state.paused && (state.dataset != null || state.publishing);
      },
      onCancelSync: () => _active?.cancel(),
      consumeLocalDataChanged: () {
        final reload = changed;
        changed = false;
        return reload;
      },
      runSync: () async {
        final before = await replica.status();
        try {
          final state = await sync();
          return AutoSyncResult(
            success: true,
            hasConflicts: state.conflicts > 0,
          );
        } catch (error) {
          final status = await replica.status();
          final category = error is ReplicaHttpException
              ? classifyHttpStatus(error.status)
              : error is FormatException
              ? SyncErrorCategory.invalidData
              : error is SyncCancelledException
              ? SyncErrorCategory.cancelled
              : classifyNetworkError(error);
          return AutoSyncResult(
            success: false,
            error: category.name,
            errorCategory: category,
            retryAfter: error is ReplicaHttpException ? error.retryAfter : null,
            hasUncertainWrites: status.publishing,
          );
        } finally {
          changed = (await replica.status()).revision != before.revision;
        }
      },
    );
  }

  /// Purpose: Enforce authorization, mutual exclusion and client cleanup.
  /// Inputs: One remote operation.
  /// Returns: Operation result.
  /// Side effects: Uses a single client per session.
  /// Notes: No discovery or probe before explicit consent.
  Future<T> _session<T>(Future<T> Function(_Dav) action) =>
      replica._guard(() async {
        final token = _active = SyncCancellationToken();
        final client = _client ?? http.Client();
        try {
          if (!await authorized()) {
            throw StateError('WebDAV authorization required');
          }
          final dav = _Dav(config, client, token);
          await replica._cursor(dav.endpoint);
          return await action(dav);
        } finally {
          _active = null;
          if (_client == null) client.close();
        }
      });

  /// Purpose: Verify write preconditions using synthetic data only.
  /// Inputs: None.
  /// Returns: Completion or an explicit capability error.
  /// Side effects: Creates the configured collection when needed and checks a disposable object.
  /// Notes: Does not create a dataset or touch legacy data.
  Future<void> probe() => _session(_prepare);

  /// Purpose: Inspect registration without reading any legacy data.
  /// Inputs: None. Returns: Dataset identifier, or null on a missing root.
  /// Side effects: Reads ROOT once. Notes: Other errors never imply absence.
  Future<String?> discover() => _session((dav) async {
    final result = await dav.request(
      'GET',
      'ROOT.json',
      accept: const {200, 404},
    );
    return result.status == 404
        ? null
        : _identity(_decode(utf8.decode(result.bytes))!, replica.appId);
  });

  /// Purpose: Prepare only the application's own v2 namespace.
  /// Inputs: Active transport.
  /// Returns: Completion after probing.
  /// Side effects: Sends MKCOL and disposable conditional requests.
  /// Notes: A configured server root does not need MKCOL.
  Future<void> _prepare(_Dav dav) async {
    if (config.remotePath.split('/').any((part) => part.isNotEmpty)) {
      await dav.mkdir(null);
    }
    await dav.mkdir('');
    await dav.probe();
  }

  /// Purpose: Synchronize or join the existing remote dataset.
  /// Inputs: Explicit approval to create a new root when none exists.
  /// Returns: Final durable status including unresolved conflicts.
  /// Side effects: Reads and conditionally publishes v2 content only.
  /// Notes: Automatic callers must leave [initialize] false. A lost bound root is never recreated.
  Future<ReplicaStatus> sync({
    bool initialize = false,
    bool createOnly = false,
    bool pullOnly = false,
    String? expectedDataset,
  }) => _session((dav) async {
    final cursor = await replica._cursor(dav.endpoint);
    var id = cursor.status.dataset;
    if (id == null) {
      final root = await dav.request(
        'GET',
        'ROOT.json',
        accept: const {200, 404},
      );
      if (root.status == 404) {
        if (!initialize) throw StateError('Explicit initialization required');
        if (!(_probedUntil?.isAfter(DateTime.now()) ?? false)) {
          await _prepare(dav);
        }
        _probedUntil = null;
        final batch =
            cursor.outgoing ??
            (await replica._freeze(dav.endpoint, _uuid.v4(), null))!;
        id = await _register(dav, batch);
        if (createOnly &&
            id != (batch.header['head'] as ReplicaValue)['dataset']) {
          throw ReplicaSetupException(ReplicaSetupIssue.remoteChanged);
        }
      } else {
        if (createOnly) {
          throw ReplicaSetupException(ReplicaSetupIssue.remoteChanged);
        }
        id = _identity(_decode(utf8.decode(root.bytes))!, replica.appId);
        if (expectedDataset != null && expectedDataset != id) {
          throw StateError('Remote registration changed');
        }
        await dav.probe();
      }
    } else if (_checkedDataset != id || expectedDataset != null) {
      final root = await dav.request('GET', 'ROOT.json');
      if (_identity(_decode(utf8.decode(root.bytes))!, replica.appId) != id) {
        throw StateError('Remote registration changed');
      }
    }
    if (expectedDataset != null && expectedDataset != id) {
      throw StateError('Remote registration changed');
    }
    _checkedDataset = id;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (await _round(dav, id, pullOnly: pullOnly)) return replica.status();
    }
    throw const ReplicaHttpException(412, null);
  });

  /// Purpose: Publish a complete candidate before competing for the sole application root.
  /// Inputs: Active transport and frozen initial checkpoint.
  /// Returns: Winning dataset ID.
  /// Side effects: Creates isolated candidate directories, validates content and registers last.
  /// Notes: Retrying a crashed initialization reuses the exact candidate.
  Future<String> _register(_Dav dav, _Batch batch) async {
    final head = batch.header['head'] as ReplicaValue;
    final id = _identity(head, replica.appId);
    final path = 'datasets/$id';
    for (final dir in [
      'datasets/',
      '$path/',
      '$path/packs/',
      '$path/snapshots/',
      '$path/blobs/',
    ]) {
      await dav.mkdir(dir);
    }
    await _upload(dav, id, batch);
    final current = '$path/CURRENT.json';
    await dav.put(current, _descriptor(head));
    final check = await dav.request('GET', current);
    _strong(check);
    if (canonicalJsonEncode(_decode(utf8.decode(check.bytes))) !=
        canonicalJsonEncode(head)) {
      throw const FormatException('Candidate changed');
    }
    await dav.put(
      'ROOT.json',
      _descriptor({
        'app': replica.appId,
        'format': 2,
        'dataset': id,
        'genesis': (head['segments'] as List).single,
      }),
    );
    final winner = await dav.request('GET', 'ROOT.json');
    return _identity(_decode(utf8.decode(winner.bytes))!, replica.appId);
  }

  /// Purpose: Upload only changed images and the immutable record pack.
  /// Inputs: Session, dataset and durable batch.
  /// Returns: Completion once all objects verify.
  /// Side effects: Writes unreferenced objects until the manifest is committed.
  /// Notes: Content digests double as idempotent names.
  Future<void> _upload(_Dav dav, String id, _Batch batch) async {
    final path = 'datasets/$id';
    final head = batch.header['head'] as ReplicaValue;
    final segments = _segments(replica.appId, id, head);
    if (sha256BytesHex(batch.payload) != segments.last) {
      throw const FormatException('Damaged pending pack');
    }
    for (final hash in (batch.header['images'] as List).cast<String>()) {
      final bytes = await replica._blob(hash);
      if (bytes == null) throw const FormatException('Missing local image');
      await dav.object('$path/blobs', hash, bytes);
    }
    await dav.object(
      '$path/${segments.length == 1 ? 'snapshots' : 'packs'}',
      segments.last,
      batch.payload,
    );
  }

  /// Purpose: Reconcile receipts before downloading or conditionally publishing edits.
  /// Inputs: Session and registered dataset.
  /// Returns: False only when an observed competing write needs a bounded retry.
  /// Side effects: Transfers and applies validated changes.
  /// Notes: Preserve the precondition across the Nextcloud time boundary. An ambiguous PUT leaves its exact bytes in SQLite.
  Future<bool> _round(_Dav dav, String id, {required bool pullOnly}) async {
    final endpoint = dav.endpoint;
    var view = await replica._cursor(endpoint);
    final target = 'datasets/$id/CURRENT.json';
    final conditional = view.outgoing == null ? view.tag : null;
    final response = await dav.request(
      'GET',
      target,
      noneMatch: conditional,
      accept: {200, if (conditional != null) 304},
    );
    final cached = response.status == 304;
    final tag = cached ? conditional! : _strong(response);
    final current = cached ? view.head! : _decode(utf8.decode(response.bytes))!;
    final segments = _segments(replica.appId, id, current);
    final remoteRev = current['revision'] as int;
    final staged = view.outgoing;
    if (staged != null) {
      final expected = staged.header['head'] as ReplicaValue;
      final receipt = (current['receipts'] as ReplicaValue)[view.writer];
      if (expected['dataset'] == id &&
          receipt == sha256BytesHex(staged.payload)) {
        if (remoteRev < (expected['revision'] as int) ||
            (remoteRev == expected['revision'] &&
                canonicalJsonEncode(current) !=
                    canonicalJsonEncode(expected))) {
          throw const FormatException('Inconsistent publication receipt');
        }
        await replica._accept(
          endpoint,
          expected,
          remoteRev == expected['revision'] ? tag : null,
          null,
        );
        view = await replica._cursor(endpoint);
      } else if (expected['dataset'] == id &&
          remoteRev == expected['revision']) {
        if (expected['revision'] == 1) {
          throw const FormatException('Missing initial receipt');
        }
      }
    }
    final last = view.status.remoteRevision;
    if (remoteRev < last ||
        (remoteRev == last &&
            canonicalJsonEncode(current) != canonicalJsonEncode(view.head))) {
      throw const FormatException('Remote history regressed');
    }
    if (remoteRev > last) {
      final base = remoteRev - segments.length + 1;
      if (last >= base &&
          (view.head!['segments'] as List).last != segments[last - base]) {
        throw const FormatException('Remote history forked');
      }
      final incoming = <ReplicaKey, String?>{};
      for (
        var index = last < base ? 0 : last - base + 1;
        index < segments.length;
        index++
      ) {
        final folder = index == 0 ? 'snapshots' : 'packs';
        final bytes = await dav.object('datasets/$id/$folder', segments[index]);
        incoming.addAll(
          await replica._inflate(
            bytes,
            id,
            index == 0 ? null : base + index - 1,
            base + index,
          ),
        );
      }
      for (final e in incoming.entries) {
        if (e.key.module != _images || e.value == null) continue;
        final image = _decode(e.value)!;
        final hash = image['sha256'] as String;
        final existing = await replica._blob(hash);
        final bytes = existing ?? await dav.object('datasets/$id/blobs', hash);
        if (bytes.length != image['bytes']) {
          throw const FormatException('Image length mismatch');
        }
        if (existing == null) await replica.stageImage(bytes);
      }
      await replica._accept(endpoint, current, tag, incoming);
    }
    if (pullOnly) return true;
    final batch = await replica._freeze(endpoint, id, tag);
    if (batch == null) return true;
    final next = batch.header['head'] as ReplicaValue;
    await _upload(dav, id, batch);
    await dav.beforeReplace(response);
    final published = await dav.request(
      'PUT',
      target,
      bytes: _descriptor(next),
      match: tag,
      accept: const {200, 201, 204, 412},
    );
    if (published.status == 412) return false;
    final nextTag = published.etag == null ? null : _strong(published);
    if (nextTag == tag) {
      throw UnsupportedError('Validator did not change after publication');
    }
    await replica._accept(endpoint, next, nextTag, null);
    return true;
  }
}
