part of 'replica.dart';

typedef ModulePoint = ({
  File file,
  DateTime date,
  int size,
  int changes,
  bool corrupt,
  bool beforeRestore,
});

/// Incremental archives during the transition from legacy module files.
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
      for (final child in ['points', 'packs', 'blobs'])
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
        if (delta.isEmpty) return last.file;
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
    if (retentionDays > 0 && !entries.any((e) => e.corrupt)) {
      final cutoff = now.subtract(Duration(days: retentionDays));
      final expired = entries.where((e) => e.date.isBefore(cutoff)).toList();
      if (expired.isNotEmpty) {
        try {
          _remove(dir, expired.map((e) => e.file), automatic: true);
        } catch (_) {
          // Retention is best effort. The newly verified point is durable.
        }
      }
    }
    return file;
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

  /// Purpose: Delete a single selected point while retaining all shared dependencies.
  /// Inputs: Archive owner and manifest.
  /// Returns: Completion.
  /// Side effects: Removes the manifest and provably unreachable content.
  /// Notes: Unknown files are never considered for deletion.
  Future<void> delete(Directory dir, File file) =>
      Isolate.run(() => _locked(dir, () => _remove(dir, [file])));

  /// Purpose: Compute obsolete objects solely from the removed points and survivors.
  /// Inputs: Owner and selected manifests.
  /// Returns: None.
  /// Side effects: Deletes owned manifests before reclaiming their unshared objects.
  /// Notes: Any corrupt survivor prevents object collection.
  void _remove(
    Directory dir,
    Iterable<File> selected, {
    bool automatic = false,
  }) {
    final root = _root(dir);
    final deleting = {for (final file in selected) file.absolute.path};
    final obsolete = <String>{};
    final retained = <String>{};
    var safe = true;
    for (final entry in _entries(dir)) {
      final id = p.basenameWithoutExtension(entry.file.path);
      try {
        final point = _manifest(root, appId, id);
        final rows = _replay(root, appId, id).rows;
        final used = deleting.contains(entry.file.absolute.path)
            ? obsolete
            : retained;
        used.addAll(point.chain.map((hash) => p.join(root, 'packs', hash)));
        for (final e in rows.entries) {
          if (e.key.module == _images) {
            used.add(blob(dir, e.value['sha256'] as String).path);
          }
        }
      } catch (_) {
        safe = false;
      }
    }
    if (automatic && !safe) return;
    for (final path in deleting) {
      final file = File(path);
      if (!owns(dir, file) || FileSystemEntity.isLinkSync(path)) {
        throw ArgumentError('Foreign point');
      }
      file.deleteSync();
    }
    if (!safe) return;
    for (final path in obsolete.difference(retained)) {
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.file) {
        File(path).deleteSync();
      }
    }
  }
}
