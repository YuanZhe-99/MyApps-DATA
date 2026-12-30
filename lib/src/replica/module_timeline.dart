part of 'replica.dart';

typedef ModulePoint = ({
  File file,
  DateTime date,
  int size,
  int changes,
  bool corrupt,
  bool beforeRestore,
});

/// Shared recovery points for file-backed and SQLite storage.
/// This adapter never writes to a live module or to the legacy blob store.
final class ModuleTimeline {
  /// Purpose: Bind an application-specific record codec to the v3 archive format.
  /// Inputs: Application ID and validated module layout.
  /// Returns: An archive controller.
  /// Side effects: None until a method is called.
  /// Notes: Uses the supplied active storage root for each operation.
  const ModuleTimeline(this.appId, this.codec);
  final String appId;
  final ReplicaMigration codec;

  /// Purpose: Resolve the independent backup directory.
  /// Inputs: Active application directory.
  /// Returns: A path outside legacy bundle discovery and image GC.
  /// Side effects: None.
  /// Notes: The application storage migration moves this directory too.
  String _root(Directory dir) =>
      p.join(dir.absolute.path, 'backups', 'timeline-v3');

  /// Purpose: Identify only v3 manifests owned by the current directory.
  /// Inputs: Application root and selected item.
  /// Returns: Whether the file belongs to this archive.
  /// Side effects: None.
  /// Notes: Never use a manifest-provided path for deletion.
  bool owns(Directory dir, File file) =>
      p.equals(file.absolute.parent.path, p.join(_root(dir), 'points')) &&
      p.extension(file.path) == '.json' &&
      _digestPattern.hasMatch(p.basenameWithoutExtension(file.path));

  /// Purpose: Locate an archived resource by validated digest.
  /// Inputs: Application root and SHA-256 digest.
  /// Returns: An immutable archive file.
  /// Side effects: None.
  /// Notes: Validate content again immediately before restoring.
  File blob(Directory dir, String hash) {
    if (!_digestPattern.hasMatch(hash)) {
      throw const FormatException('Invalid blob name');
    }
    return File(p.join(_root(dir), 'blobs', hash));
  }

  /// Purpose: List point headers without replaying record history.
  /// Inputs: Current application directory.
  /// Returns: Newest first, retaining damaged points for user inspection.
  /// Side effects: Reads small manifests and segment metadata only.
  /// Notes: Size describes the manifest and its final segment.
  Future<List<ModulePoint>> list(Directory dir) =>
      Isolate.run(() => _entries(dir));

  /// Purpose: Inspect archived manifests inside the worker.
  /// Inputs: Application directory.
  /// Returns: Sorted point descriptions.
  /// Side effects: Reads archive metadata.
  /// Notes: Never follows links in the listing.
  List<ModulePoint> _entries(Directory dir) {
    final root = _root(dir);
    final points = Directory(p.join(root, 'points'));
    if (!points.existsSync()) return [];
    final result = <ModulePoint>[];
    for (final file in points.listSync(followLinks: false).whereType<File>()) {
      if (!owns(dir, file)) continue;
      final stat = file.statSync();
      try {
        final point = _manifest(
          root,
          appId,
          p.basenameWithoutExtension(file.path),
        );
        for (final hash in point.chain) {
          if (FileSystemEntity.typeSync(
                p.join(root, 'packs', hash),
                followLinks: false,
              ) !=
              FileSystemEntityType.file) {
            throw const FormatException('Incomplete archive chain');
          }
        }
        final bytes = File(
          p.join(root, 'packs', point.chain.last),
        ).lengthSync();
        result.add((
          file: file,
          date: point.info.created.toLocal(),
          size: stat.size + bytes,
          changes: point.info.changedRecords,
          corrupt: false,
          beforeRestore: point.info.label == 'beforeRestore',
        ));
      } catch (_) {
        result.add((
          file: file,
          date: stat.modified,
          size: stat.size,
          changes: 0,
          corrupt: true,
          beforeRestore: false,
        ));
      }
    }
    return result..sort((a, b) => b.date.compareTo(a.date));
  }

  /// Purpose: Serialize archival and pruning across independent invocations.
  /// Inputs: Application directory and synchronous worker operation.
  /// Returns: Worker result.
  /// Side effects: Acquires a short-lived archive file lock.
  /// Notes: A conflicting writer fails closed and the next trigger can retry.
  T _locked<T>(Directory dir, T Function() body) {
    if (FileSystemEntity.isLinkSync(p.join(dir.path, 'backups'))) {
      throw const FormatException('Linked backup path');
    }
    final root = Directory(_root(dir))..createSync(recursive: true);
    for (final path in [
      root.path,
      for (final child in ['points', 'packs', 'blobs', 'archive.lock'])
        p.join(root.path, child),
    ]) {
      if (FileSystemEntity.isLinkSync(path)) {
        throw const FormatException('Linked archive path');
      }
    }
    final lock = File(
      p.join(root.path, 'archive.lock'),
    ).openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.exclusive);
      return body();
    } finally {
      lock.closeSync();
    }
  }

  /// Purpose: Capture a stable file-backed revision in the independent timeline.
  /// Inputs: Active directory, time, retention in days and optional restore protection.
  /// Returns: Published manifest, or the prior one if the data is identical.
  /// Side effects: Reads only registered files and referenced images, publishes changed objects.
  /// Notes: The live file store still requires a full read while the SQLite engine supports direct deltas.
  Future<File> capture(
    Directory dir,
    DateTime now,
    int retentionDays, {
    bool beforeRestore = false,
  }) => Isolate.run(
    () => _locked(dir, () => _capture(dir, now, retentionDays, beforeRestore)),
  );

  /// Purpose: Build a delta and publish the manifest last.
  /// Inputs: Stable storage directory, retention policy and protection flag.
  /// Returns: Manifest file.
  /// Side effects: Writes archive objects and expires only validated old points.
  /// Notes: Recheck all source hashes before publishing to reject a concurrent save.
  File _capture(
    Directory dir,
    DateTime now,
    int retentionDays,
    bool beforeRestore,
  ) {
    final root = _root(dir);
    final files = <String, String?>{};
    final all = <ReplicaKey, String?>{};
    final images = <String>{};
    for (final module in codec.registry.modules) {
      final path = p.join(dir.path, module.fileName);
      final kind = FileSystemEntity.typeSync(path, followLinks: false);
      if (kind == FileSystemEntityType.notFound) {
        files[path] = null;
        continue;
      }
      if (kind != FileSystemEntityType.file) {
        throw const FormatException('Invalid source file');
      }
      final bytes = File(path).readAsBytesSync();
      files[path] = sha256BytesHex(bytes);
      final source = utf8.decode(bytes);
      final rows = codec.split(module.moduleId, source);
      if (canonicalJsonEncode(
            jsonDecode(codec.document(module.moduleId, rows)!),
          ) !=
          canonicalJsonEncode(jsonDecode(source))) {
        throw const FormatException('Lossy backup conversion');
      }
      for (final e in rows.entries) {
        all[e.key] = _encode(e.key, e.value);
      }
      images.addAll(module.referencedImages?.call(source) ?? const {});
    }
    if (all.isEmpty) throw StateError('No registered data');
    for (final name in images) {
      _checkName(name);
      final image = File(p.join(dir.path, 'images', name));
      if (FileSystemEntity.isLinkSync(image.parent.path) ||
          FileSystemEntity.isLinkSync(image.path) ||
          image.lengthSync() > _maxObject) {
        throw const FormatException('Invalid source image');
      }
      final bytes = image.readAsBytesSync();
      final hash = sha256BytesHex(bytes);
      final key = Replica.imageKey(name);
      all[key] = _encode(key, {'sha256': hash, 'bytes': bytes.length});
      files[image.path] = hash;
      _publish(blob(dir, hash), bytes);
    }
    for (final entry in files.entries) {
      final file = File(entry.key);
      final after = file.existsSync()
          ? sha256BytesHex(file.readAsBytesSync())
          : null;
      if (entry.value != after) {
        throw StateError('Source changed during capture');
      }
    }
    final entries = _entries(dir);
    final last = entries.firstOrNull;
    final chain = <String>[];
    int? parent;
    final delta = <ReplicaKey, String?>{};
    if (last != null && !last.corrupt && !last.date.isAfter(now)) {
      final id = p.basenameWithoutExtension(last.file.path);
      final prior = _manifest(root, appId, id);
      try {
        final previous = _replay(root, appId, id);
        for (final e in previous.rows.entries) {
          if (!all.containsKey(e.key)) delta[e.key] = null;
        }
        for (final e in all.entries) {
          if (e.value != _encode(e.key, previous.rows[e.key])) {
            delta[e.key] = e.value;
          }
        }
        if (delta.isEmpty) return _expire(dir, now, retentionDays, last.file);
        if (prior.chain.length < 64) {
          parent = previous.revision;
          chain.addAll(prior.chain);
        } else {
          delta.clear();
        }
      } on FormatException {
        // A damaged ancestor must not make a new point depend on it.
        delta.clear();
      }
    }
    if (parent == null) delta.addAll(all);
    final revision = (parent ?? 0) + 1;
    final bytes = _pack(appId, 'archive', parent, revision, delta);
    final hash = sha256BytesHex(bytes);
    _publish(File(p.join(root, 'packs', hash)), bytes);
    final manifest = utf8.encode(
      const JsonEncoder.withIndent('  ').convert({
        'format': 3,
        'app': appId,
        'revision': revision,
        'created': now.toUtc().toIso8601String(),
        'label': beforeRestore ? 'beforeRestore' : null,
        'chain': [...chain, hash],
        'changed': delta.length,
      }),
    );
    final id = sha256BytesHex(manifest);
    final file = File(p.join(root, 'points', '$id.json'));
    _publish(file, manifest);
    _replay(root, appId, id);
    return _expire(dir, now, retentionDays, file);
  }

  /// Purpose: Rebuild and validate legacy module strings in memory before restore.
  /// Inputs: Active directory and selected manifest.
  /// Returns: Allowlisted data and independent image references.
  /// Side effects: Reads verified archive segments and media.
  /// Notes: Only application metadata is reconstructed, never sync configuration.
  Future<ReplicaValue> bundle(Directory dir, File file) => Isolate.run(() {
    if (!owns(dir, file)) throw ArgumentError('Foreign point');
    final point = _replay(
      _root(dir),
      appId,
      p.basenameWithoutExtension(file.path),
    );
    final result = <String, Object?>{};
    final requiredImages = <String>{};
    for (final module in codec.registry.modules) {
      final text = codec.document(module.moduleId, point.rows);
      if (text != null) {
        result[module.fileName] = text;
        requiredImages.addAll(module.referencedImages?.call(text) ?? const {});
      }
    }
    if (result.isEmpty ||
        point.rows.keys.any(
          (key) =>
              key.module != _images && !codec.layout.containsKey(key.module),
        )) {
      throw const FormatException('Unrecognized backup module');
    }
    final refs = {
      for (final e in point.rows.entries)
        if (e.key.module == _images) 'images/${e.key.id}': e.value['sha256'],
    };
    if (refs.length != requiredImages.length ||
        requiredImages.any((name) => !refs.containsKey('images/$name'))) {
      throw const FormatException('Image inventory mismatch');
    }
    if (refs.isNotEmpty) result['_imageRefs'] = refs;
    return result;
  });

  /// Purpose: Apply retention once to the entire expired prefix.
  /// Inputs: Archive owner, capture time, age limit, current point and optional ledger.
  /// Returns: The current point under its final content hash.
  /// Side effects: Compacts eligible chains while the caller holds the archive lock.
  /// Notes: A failed cleanup must never hide a successful capture.
  File _expire(
    Directory dir,
    DateTime now,
    int days,
    File keep, {
    _Ledger? ledger,
  }) {
    if (days <= 0) return keep;
    final cutoff = now.subtract(Duration(days: days));
    try {
      final entries = _entries(dir);
      if (entries.any((point) => point.corrupt)) return keep;
      final expired = [
        for (final point in entries)
          if (point.date.isBefore(cutoff) && point.file.path != keep.path)
            point.file,
      ];
      if (expired.isEmpty) return keep;
      final moved = _remove(dir, expired, ledger: ledger, automatic: true);
      return moved[keep.path] ?? keep;
    } catch (_) {
      return keep;
    }
  }

  /// Purpose: Delete a selected point and fold its changes into each successor.
  /// Inputs: Archive owner, manifest and optional active workspace.
  /// Returns: Paths of any replacement manifests, keyed by previous path.
  /// Side effects: Performs the work on the SQLite writer or an isolated file worker.
  /// Notes: The same lock covers compaction and advancement of the SQLite cursor.
  Future<Map<String, File>> delete(
    Directory dir,
    File file, {
    ReplicaWorkspace? workspace,
  }) async {
    final db = await workspace?._current(dir);
    return _deletePoint(dir, file, db);
  }

  /// Purpose: Keep host callbacks outside the worker closure.
  /// Inputs: Archive owner, selected point and active writer if available.
  /// Returns: Replacements for the current list of points.
  /// Side effects: Locks the archive for one deletion.
  /// Notes: A stale selection cannot delete a different recovery point.
  Future<Map<String, File>> _deletePoint(
    Directory dir,
    File file,
    Replica? db,
  ) => db == null
      ? Isolate.run(() => _locked(dir, () => _remove(dir, [file])))
      : db._run(
          (ledger) => _locked(dir, () => _remove(dir, [file], ledger: ledger)),
        );

  /// Purpose: Retain each logical snapshot using its nearest surviving ancestor.
  /// Inputs: Archive owner, selected manifests and optional SQLite ledger.
  /// Returns: Old paths mapped to the verified replacements.
  /// Side effects: Publishes replacements before retiring manifests and unshared content.
  /// Notes: Compare complete chain prefixes. Independent checkpoints can share a revision.
  Map<String, File> _remove(
    Directory dir,
    List<File> selected, {
    _Ledger? ledger,
    bool automatic = false,
  }) {
    final root = _root(dir);
    for (final file in selected) {
      if (!owns(dir, file) ||
          FileSystemEntity.typeSync(file.path, followLinks: false) !=
              FileSystemEntityType.file) {
        throw ArgumentError('Foreign or missing point');
      }
    }
    final deleting = {for (final file in selected) file.absolute.path};
    final obsolete = <String>{}, retained = <String>{};
    final survivors = <({RecoveryPoint info, List<String> chain})>[];
    final verifiedImages = <String, int>{};
    var collect = true;
    for (final entry in _entries(dir)) {
      final id = p.basenameWithoutExtension(entry.file.path);
      final remove = deleting.contains(entry.file.path);
      try {
        final point = _manifest(root, appId, id);
        if (!remove) {
          survivors.add(point);
          continue;
        }
        final rows = _replay(
          root,
          appId,
          id,
          verifiedImages: verifiedImages,
        ).rows;
        obsolete.addAll(point.chain.map((hash) => p.join(root, 'packs', hash)));
        for (final e in rows.entries) {
          if (e.key.module == _images) {
            obsolete.add(blob(dir, e.value['sha256'] as String).path);
          }
        }
      } catch (_) {
        if (automatic || !remove) rethrow;
        // A user can delete a broken manifest, but its references are unknown.
        collect = false;
      }
    }
    final moved = <String, File>{};
    final prefixes = <String, ({String id, List<String> chain})>{};
    final created = <File>[];
    final retired = <String, Uint8List>{};
    survivors.sort((a, b) => a.chain.length.compareTo(b.chain.length));
    try {
      for (final point in survivors) {
        final original = point.chain;
        final key = original.join();
        var length = original.length - 1;
        while (length > 0 &&
            !prefixes.containsKey(original.take(length).join())) {
          length--;
        }
        final base = prefixes[original.take(length).join()];
        final chain = [...?base?.chain];
        final id = point.info.id;
        final after = _replay(root, appId, id, verifiedImages: verifiedImages);
        for (final e in after.rows.entries) {
          if (e.key.module == _images) {
            retained.add(blob(dir, e.value['sha256'] as String).path);
          }
        }
        var changed = point.info.changedRecords;
        if (length + 1 == original.length) {
          chain.add(original.last);
        } else {
          // Only the first retained child of a gap needs a new segment.
          final before = base == null
              ? null
              : _replay(root, appId, base.id, verifiedImages: verifiedImages);
          final delta = <ReplicaKey, String?>{};
          for (final k in {...?before?.rows.keys, ...after.rows.keys}) {
            final value = _encode(k, after.rows[k]);
            if (_encode(k, before?.rows[k]) != value) delta[k] = value;
          }
          final data = _pack(
            appId,
            'archive',
            before?.revision,
            after.revision,
            delta,
          );
          final hash = sha256BytesHex(data);
          final pack = File(p.join(root, 'packs', hash));
          if (!pack.existsSync()) created.add(pack);
          _publish(pack, data);
          chain.add(hash);
          changed = delta.length;
        }
        retained.addAll(chain.map((hash) => p.join(root, 'packs', hash)));
        prefixes[key] = (id: id, chain: chain);
        if (chain.join() == key) continue;
        obsolete.addAll(original.map((hash) => p.join(root, 'packs', hash)));
        final old = File(p.join(root, 'points', '$id.json'));
        final doc = jsonDecode(utf8.decode(_verified(old, id))) as ReplicaValue;
        doc['chain'] = chain;
        doc['changed'] = changed;
        final bytes = utf8.encode(
          const JsonEncoder.withIndent('  ').convert(doc),
        );
        final next = sha256BytesHex(bytes);
        final file = File(p.join(root, 'points', '$next.json'));
        if (!file.existsSync()) created.add(file);
        _publish(file, bytes);
        final expected = after.rows;
        final actual = _replay(
          root,
          appId,
          next,
          verifiedImages: verifiedImages,
        ).rows;
        if (actual.length != expected.length ||
            expected.keys.any(
              (k) => _encode(k, expected[k]) != _encode(k, actual[k]),
            )) {
          throw const FormatException('Changed recovery point');
        }
        moved[old.path] = file;
      }
      // Retire the selected point last. If the OS refuses a rename or delete,
      // the old packs are still intact and only small manifests need restoring.
      final live = moved.values.map((file) => file.path).toSet();
      for (final path in {...moved.keys, ...deleting}.difference(live)) {
        final file = File(path);
        if (collect || moved.containsKey(path)) {
          retired[path] = _verified(file, p.basenameWithoutExtension(path));
        }
        file.deleteSync();
      }
      if (ledger != null && moved.isNotEmpty) {
        final cursor = 'archive:${sha256Hex(root)}';
        final current = ledger.get(cursor);
        final replacement = moved[p.join(root, 'points', '$current.json')];
        if (replacement != null) {
          ledger.set(cursor, p.basenameWithoutExtension(replacement.path));
        }
      }
    } catch (_) {
      for (final entry in retired.entries) {
        _publish(File(entry.key), entry.value);
      }
      for (final file in created.reversed) {
        if (file.existsSync()) file.deleteSync();
      }
      rethrow;
    }
    if (collect) {
      for (final path in obsolete.difference(retained)) {
        try {
          if (FileSystemEntity.typeSync(path, followLinks: false) ==
              FileSystemEntityType.file) {
            File(path).deleteSync();
          }
        } on FileSystemException {
          // A locked, unreachable object cannot invalidate a committed point.
        }
      }
    }
    return moved;
  }
}
