part of 'replica.dart';

typedef RecoveryPoint = ({
  String id,
  DateTime created,
  int revision,
  String? label,
  int segments,
  int changedRecords,
});

/// Bounds inflated JSON before constructing a Dart object tree.
final class _LimitedBytes implements Sink<List<int>> {
  final bytes = BytesBuilder(copy: false);

  /// Purpose: Accumulate a bounded chunk.
  /// Inputs: Decompressed bytes.
  /// Returns: None.
  /// Side effects: Buffers bytes or fails at the limit.
  /// Notes: The compressed length alone cannot bound allocation.
  @override
  void add(List<int> data) {
    if (bytes.length + data.length > _maxObject) {
      throw const FormatException('Oversized pack');
    }
    bytes.add(data);
  }

  /// Purpose: Complete conversion.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: None.
  /// Notes: The owner takes the bytes after closing.
  @override
  void close() {}
}

/// Purpose: Encode a bounded checkpoint or delta with its application identity.
/// Inputs: App, stream, range and canonical records.
/// Returns: Gzip payload.
/// Side effects: None.
/// Notes: A null parent denotes a complete checkpoint.
Uint8List _pack(String app, String stream, int? parent, int rev, _Rows rows) {
  final raw = utf8.encode(
    jsonEncode({
      'format': 1,
      'app': app,
      'stream': stream,
      'parent': parent,
      'revision': rev,
      'rows': [
        for (final e in rows.entries)
          [e.key.module, e.key.id, _decode(e.value)],
      ],
    }),
  );
  if (raw.length > _maxObject) throw const FormatException('Oversized pack');
  final packed = Uint8List.fromList(gzip.encode(raw));
  if (packed.length > _maxObject) throw const FormatException('Oversized pack');
  return packed;
}

/// Purpose: Verify one pack's identity, ancestry and record keys.
/// Inputs: Compressed bytes and expected metadata.
/// Returns: Validated changes and revision.
/// Side effects: None.
/// Notes: Rejects duplicate keys rather than taking the last row.
({int revision, _Rows rows}) _unpack(
  Uint8List data,
  String app,
  String stream,
  int? parent,
) {
  final out = _LimitedBytes();
  gzip.decoder.startChunkedConversion(out)
    ..add(data)
    ..close();
  final payload =
      jsonDecode(utf8.decode(out.bytes.takeBytes())) as ReplicaValue;
  final rev = payload['revision'] as int;
  if (payload['format'] != 1 ||
      payload['app'] != app ||
      payload['stream'] != stream ||
      payload['parent'] != parent ||
      rev <= (parent ?? -1)) {
    throw const FormatException('Invalid pack lineage');
  }
  final rows = <ReplicaKey, String?>{};
  for (final row in payload['rows'] as List) {
    if (row is! List || row.length != 3) {
      throw const FormatException('Invalid row');
    }
    final key = (module: row[0] as String, id: row[1] as String);
    if (rows.containsKey(key)) throw const FormatException('Duplicate row');
    rows[key] = _encode(key, row[2] as ReplicaValue?);
  }
  return (revision: rev, rows: rows);
}

/// Purpose: Load an immutable manifest by digest without trusting its path.
/// Inputs: Archive root, application and manifest ID.
/// Returns: Verified point metadata and ordered object IDs.
/// Side effects: Reads the manifest only.
/// Notes: The archive contains no synchronization state or credentials.
({RecoveryPoint info, List<String> chain}) _manifest(
  String root,
  String app,
  String id,
) {
  final raw = _verified(File(p.join(root, 'points', '$id.json')), id);
  final doc = jsonDecode(utf8.decode(raw)) as ReplicaValue;
  final chain = (doc['chain'] as List).cast<String>();
  if (doc['format'] != 3 ||
      doc['app'] != app ||
      chain.isEmpty ||
      chain.length > 64 ||
      !chain.every(_digestPattern.hasMatch)) {
    throw const FormatException('Invalid backup manifest');
  }
  return (
    info: (
      id: id,
      created: DateTime.parse(doc['created'] as String).toUtc(),
      revision: doc['revision'] as int,
      label: doc['label'] as String?,
      segments: chain.length,
      changedRecords: doc['changed'] as int,
    ),
    chain: chain,
  );
}

/// Purpose: Archive changed rows and their images before advancing the cursor.
/// Inputs: Worker, dedicated archive root and optional name.
/// Returns: The published point or null for unchanged automatic archiving.
/// Side effects: Publishes immutable files, then records the manifest ID locally.
/// Notes: An absent cursor starts an independent full checkpoint.
RecoveryPoint? _archive(_Ledger db, String root, String? label) {
  if (p.equals(db.path, root) || p.isWithin(db.path, root)) {
    throw ArgumentError('Archive must be independent');
  }
  final cursor = 'archive:${sha256Hex(root)}';
  final last = db.get(cursor);
  final prior = last == null ? null : _manifest(root, db.app, last);
  final rev = db.revision;
  if (prior?.info.revision == rev && label == null) return null;
  final parent = prior == null || prior.chain.length >= 64
      ? null
      : prior.info.revision;
  final chain = <String>[if (parent != null) ...prior!.chain];
  final batch = <ReplicaKey, String?>{};
  if (parent != rev) {
    final rows = parent == null
        ? db.db.select(
            'SELECT module,id,value FROM items WHERE value IS NOT NULL ORDER BY module,id',
          )
        : db.db.select(
            'SELECT module,id,value FROM changes WHERE rev>? ORDER BY rev',
            [parent],
          );
    for (final row in rows) {
      batch[_key(row)] = row['value'] as String?;
    }
    for (final entry in batch.entries) {
      if (entry.key.module != _images || entry.value == null) continue;
      final image = _decode(entry.value)!;
      _publish(
        File(p.join(root, 'blobs', image['sha256'] as String)),
        db.image(image),
      );
    }
    final bytes = _pack(db.app, 'archive', parent, rev, batch);
    final hash = sha256BytesHex(bytes);
    _publish(File(p.join(root, 'packs', hash)), bytes);
    chain.add(hash);
  }
  final manifest = utf8.encode(
    const JsonEncoder.withIndent('  ').convert({
      'format': 3,
      'app': db.app,
      'revision': rev,
      'created': DateTime.now().toUtc().toIso8601String(),
      'label': label,
      'chain': chain,
      'changed': batch.length,
    }),
  );
  final id = sha256BytesHex(manifest);
  _publish(File(p.join(root, 'points', '$id.json')), manifest);
  final saved = _manifest(root, db.app, id).info;
  db.set(cursor, id);
  return saved;
}

/// Purpose: Reconstruct a point using only independent backup objects.
/// Inputs: Archive location, application, point ID and optional verified image sizes.
/// Returns: Materialized records after validating all referenced content.
/// Side effects: Reads archive files.
/// Notes: Share sizes only across reads protected by one archive lock. Restore always rechecks.
ReplicaSnapshot _replay(
  String root,
  String app,
  String id, {
  Map<String, int>? verifiedImages,
}) {
  final point = _manifest(root, app, id);
  int? parent;
  final rows = <ReplicaKey, ReplicaValue>{};
  for (final hash in point.chain) {
    final pack = _unpack(
      _verified(File(p.join(root, 'packs', hash)), hash),
      app,
      'archive',
      parent,
    );
    parent = pack.revision;
    for (final e in pack.rows.entries) {
      if (e.value == null) {
        rows.remove(e.key);
      } else {
        rows[e.key] = _decode(e.value)!;
      }
    }
  }
  if (parent != point.info.revision) {
    throw const FormatException('Incomplete backup');
  }
  for (final e in rows.entries) {
    if (e.key.module != _images) continue;
    final hash = e.value['sha256'] as String;
    final length =
        verifiedImages?[hash] ??
        _verified(File(p.join(root, 'blobs', hash)), hash).length;
    if (length != e.value['bytes']) {
      throw const FormatException('Invalid archived resource');
    }
    verifiedImages?[hash] = length;
  }
  return (revision: point.info.revision, rows: rows);
}

/// Independent, incremental backups for a replica.
final class ReplicaTimeline {
  /// Purpose: Use a dedicated archive outside the active database directory.
  /// Inputs: Open replica and archive location.
  /// Returns: A timeline controller.
  /// Side effects: None until accessed.
  /// Notes: A fresh replica can read the same archive.
  ReplicaTimeline(this.replica, Directory directory)
    : _path = p.normalize(directory.absolute.path);
  final Replica replica;
  final String _path;

  /// Purpose: Publish a recovery point.
  /// Inputs: Optional label.
  /// Returns: New metadata, or null if nothing changed.
  /// Side effects: Archives only records changed since the last point.
  /// Notes: A label can name an existing revision without copying data.
  Future<RecoveryPoint?> archive({String? label}) {
    final root = _path;
    return replica._run((db) => _archive(db, root, label));
  }

  /// Purpose: List saved manifests newest first.
  /// Inputs: None.
  /// Returns: Point metadata.
  /// Side effects: Reads manifests without inflating packs.
  /// Notes: Unexpected filenames are ignored. Invalid manifests fail closed.
  Future<List<RecoveryPoint>> list() {
    final root = _path;
    return replica._run((db) {
      final dir = Directory(p.join(root, 'points'));
      if (!dir.existsSync()) return <RecoveryPoint>[];
      final result = <RecoveryPoint>[];
      for (final file in dir.listSync(followLinks: false).whereType<File>()) {
        final id = p.basenameWithoutExtension(file.path);
        if (p.extension(file.path) == '.json' && _digestPattern.hasMatch(id)) {
          result.add(_manifest(root, db.app, id).info);
        }
      }
      return result..sort((a, b) => b.created.compareTo(a.created));
    });
  }

  /// Purpose: Verify a complete point before showing a diff.
  /// Inputs: Manifest ID.
  /// Returns: Historical snapshot.
  /// Side effects: Reads archive only.
  /// Notes: No live values or credentials are consulted.
  Future<ReplicaSnapshot> preview(String id) {
    final root = _path;
    return replica._run((db) => _replay(root, db.app, id));
  }

  /// Purpose: Restore selected records as a new edit while keeping sync paused.
  /// Inputs: Manifest, reviewed local revision, persistent host pause and optional key set.
  /// Returns: New revision.
  /// Side effects: Pauses the host, archives the previous state, restores verified resources and records.
  /// Notes: Callers must include dependent keys. Unknown publications block restore.
  Future<int> restore(
    String id, {
    required int expectedRevision,
    required Future<void> Function() disableAutoSync,
    Set<ReplicaKey>? keys,
  }) => replica._guard(() async {
    await preview(id);
    await disableAutoSync();
    return _restore(id, expectedRevision, keys);
  });

  /// Purpose: Isolate record replacement from the host's non-transferable pause callback.
  /// Inputs: Point, expected revision and optional keys.
  /// Returns: Restored revision.
  /// Side effects: Writes protection point, images and records.
  /// Notes: Revalidates after the asynchronous pause.
  Future<int> _restore(String id, int expectedRevision, Set<ReplicaKey>? keys) {
    final root = _path;
    return replica._run((db) {
      final status = db.status();
      if (status.revision != expectedRevision ||
          status.publishing ||
          status.conflicts != 0) {
        throw StateError('Restore requires a stable reviewed revision');
      }
      final point = _replay(root, db.app, id);
      final selected =
          keys ?? {...db.snapshot(null).rows.keys, ...point.rows.keys};
      _archive(db, root, 'beforeRestore');
      final delta = <ReplicaKey, ReplicaValue?>{};
      for (final key in selected) {
        final value = point.rows[key];
        if (key.module == _images && value != null) {
          final hash = value['sha256'] as String;
          db.stageImage(_verified(File(p.join(root, 'blobs', hash)), hash));
        }
        delta[key] = value;
      }
      return db.edit(delta, expectedRevision, source: 'restore');
    });
  }

  /// Purpose: Permit publishing a reviewed restore.
  /// Inputs: Current reviewed revision.
  /// Returns: Completion.
  /// Side effects: Clears the local pause only.
  /// Notes: The host separately controls its auto-sync setting.
  Future<void> approveRestore(int expectedRevision) =>
      replica._run<Object?>((db) {
        if (db.revision != expectedRevision) throw StateError('Stale revision');
        db.set('paused', '0');
        return null;
      });
}
