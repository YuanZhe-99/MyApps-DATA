part of 'replica.dart';

// Keep the network session, callbacks and widget tree out of worker messages.
extension _DocumentCommands on Replica {
  Future<int> _reviewRows(
    ReplicaChanges choices,
    ReplicaChanges other,
    int revision,
  ) => _run((db) => db.applyReview(choices, other, revision));
  Future<String?> _document(String name) => _run((db) => db.document(name));
  Future<void> _projectSince(int revision) =>
      _run((db) => db.projectImages(afterRevision: revision));
}

/// Materialized, validated documents for a single archive or compatibility read.
typedef ReplicaExport = ({
  Map<String, String> documents,
  Map<String, Uint8List> images,
});

/// Purpose: Keep row membership and the application-defined display order consistent.
/// Inputs: The merged working set and both possible header sources.
/// Returns: None. Side effects: Rebuilds only collection order metadata.
/// Notes: Never use this to validate an untrusted remote snapshot. Validate it first.
void _repairOrder(
  ReplicaMigration codec,
  ReplicaChanges rows,
  ReplicaChanges other,
) {
  for (final module in codec.layout.entries) {
    final key = (module: module.key, id: 'header');
    final keys = rows.keys.where(
      (k) => k.module == module.key && k.id != 'header' && rows[k] != null,
    );
    if (rows[key] == null && keys.isEmpty) continue;
    final head = rows[key] ?? other[key];
    if (head == null) throw const FormatException('Missing module header');
    final order = head['order'] as ReplicaValue;
    final alternative = other[key]?['order'] as ReplicaValue?;
    final groups = <String, Set<String>>{};
    for (final k in keys) {
      final field = (jsonDecode(k.id) as List).first as String;
      (groups[field] ??= <String>{}).add(k.id);
    }
    final rebuilt = <String, List<String>>{};
    for (final field in {...order.keys, ...groups.keys}) {
      final members = groups[field] ?? <String>{};
      final ids = <String>[];
      for (final sequence in [order[field], alternative?[field]]) {
        if (sequence is List) {
          for (final id in sequence.cast<String>()) {
            if (members.remove(id)) ids.add(id);
          }
        }
      }
      rebuilt[field] = [...ids, ...(members.toList()..sort())];
    }
    rows[key] = {...head, 'order': rebuilt};
  }
}

/// Purpose: Detect a conflict about row membership alone.
/// Inputs: A common ancestor and both new headers.
/// Returns: True only when fields and relative order of surviving old rows agree.
/// Side effects: None. Notes: Independent appends should not require manual review.
bool _compatibleOrder(
  ReplicaValue? ancestor,
  ReplicaValue? local,
  ReplicaValue? remote,
) {
  if (local == null ||
      remote == null ||
      canonicalJsonEncode(local['fields']) !=
          canonicalJsonEncode(remote['fields'])) {
    return false;
  }
  final left = local['order'] as ReplicaValue;
  final right = remote['order'] as ReplicaValue;
  for (final field in {...left.keys, ...right.keys}) {
    final a = (left[field] as List?) ?? const [];
    final b = (right[field] as List?) ?? const [];
    final common = a.toSet().intersection(b.toSet());
    if (canonicalJsonEncode(a.where(common.contains).toList()) !=
        canonicalJsonEncode(b.where(common.contains).toList())) {
      return false;
    }
  }
  return true;
}

extension _Documents on _Ledger {
  /// Purpose: Append an independent SQLite delta in the same format as file backups.
  /// Inputs: Application root, retention days and protection intent. Returns: Manifest.
  /// Side effects: Publishes a verified point. Notes: Deleting the last point resets the cursor.
  File archiveDocuments(String path, int retention, bool protect) {
    final dir = Directory(path);
    final timeline = ModuleTimeline(app, codec!);
    return timeline._locked(dir, () {
      final root = timeline._root(dir);
      final cursor = 'archive:${sha256Hex(root)}';
      final prior = get(cursor);
      if (prior != null &&
          !File(p.join(root, 'points', '$prior.json')).existsSync()) {
        db.execute('DELETE FROM meta WHERE name=?', [cursor]);
      }
      final saved = _archive(this, root, protect ? 'beforeRestore' : null);
      final id = saved?.id ?? get(cursor)!;
      if (retention > 0 && saved != null) {
        final cutoff = DateTime.now().subtract(Duration(days: retention));
        final entries = timeline._entries(dir);
        final expired = entries.where(
          (e) =>
              !e.corrupt &&
              e.date.isBefore(cutoff) &&
              p.basenameWithoutExtension(e.file.path) != id,
        );
        if (expired.isNotEmpty) {
          timeline._remove(dir, expired.map((e) => e.file), automatic: true);
        }
      }
      return File(p.join(root, 'points', '$id.json'));
    });
  }

  /// Purpose: Apply exactly the reviewed differences and repair dependent order indexes.
  /// Inputs: Complete choices, optional alternate headers, and the reviewed revision.
  /// Returns: Committed revision. Side effects: Revalidates referenced media and known schemas.
  /// Notes: Unselected local-only records cannot silently return on a join.
  int applyReview(
    ReplicaChanges choices,
    ReplicaChanges alternatives,
    int expected,
  ) {
    final current = snapshot(null).rows;
    final rows = ReplicaChanges.of(current)..addAll(choices);
    _repairOrder(codec!, rows, {...current, ...alternatives});
    final needed = validateDocuments(rows, requireImages: false);
    for (final name in needed) {
      final key = Replica.imageKey(name);
      rows[key] ??= alternatives[key];
      if (rows[key] == null) {
        throw const FormatException('Missing reviewed image');
      }
    }
    for (final key in rows.keys.where(
      (k) => k.module == _images && !needed.contains(k.id),
    )) {
      rows[key] = null;
    }
    normalizeMerged(rows);
    validateDocuments(rows);
    return edit(rows, expected, source: 'review');
  }

  /// Purpose: Reconstruct the complete server baseline independently of local drafts.
  /// Inputs: An ordered set of authenticated changes. Returns: None.
  /// Side effects: Rejects invalid records before advancing a cursor.
  /// Notes: A partial merge can never be the source of remote validation.
  void verifyIncoming(_Rows incoming) {
    final rows = <ReplicaKey, ReplicaValue?>{
      for (final r in db.select(
        'SELECT module,id,base FROM items WHERE base IS NOT NULL',
      ))
        _key(r): _decode(r['base']),
      for (final e in incoming.entries) e.key: _decode(e.value),
    };
    final images = validateDocuments(rows);
    for (final e in incoming.entries) {
      if (e.key.module == _images &&
          e.value != null &&
          !images.contains(e.key.id)) {
        throw const FormatException('Unreferenced remote image');
      }
    }
  }

  /// Purpose: Apply only explicitly registered, synchronous domain rules to concurrent edits.
  /// Inputs: Validated server changes and modules protected from broad deletion.
  /// Returns: Overrides of local values. Side effects: None.
  /// Notes: Existing conflicts and mergers requiring choices use the ordinary review path.
  _Rows mergeConcurrent(_Rows incoming, Set<String> protected) {
    final c = codec!;
    final overrides = <ReplicaKey, String?>{};
    for (final name in c.concurrentMerges) {
      if (protected.contains(name) ||
          !incoming.keys.any((k) => k.module == name)) {
        continue;
      }
      if (db.select('SELECT 1 FROM items WHERE module=? AND dirty=1 LIMIT 1', [
            name,
          ]).isEmpty ||
          db.select(
            'SELECT 1 FROM items WHERE module=? AND conflict=1 LIMIT 1',
            [name],
          ).isNotEmpty) {
        continue;
      }
      final base = <ReplicaKey, ReplicaValue?>{
        for (final item in db.select(
          'SELECT module,id,base FROM items WHERE module=? AND base IS NOT NULL',
          [name],
        ))
          _key(item): _decode(item['base']),
      };
      final remote = ReplicaChanges.of(base)
        ..addAll({
          for (final e in incoming.entries.where((e) => e.key.module == name))
            e.key: _decode(e.value),
        });
      final local = snapshot(name).rows;
      final here = c.document(name, local),
          there = c.document(name, remote),
          ancestor = c.document(name, base);
      if (here == null || there == null || there == ancestor) continue;
      final module = c.registry.byModuleId[name]!;
      final result = module.merge(
        localJson: here,
        remoteJson: there,
        baseJson: ancestor,
        autoResolve: false,
      );
      if (result is! ModuleMergeOutcome || result.conflicts.isNotEmpty) {
        continue;
      }
      final merged = result.mergedJson!;
      final transformed =
          module.preUploadTransform?.call(
            ModuleUploadContext(
              nextJson: merged,
              baseJson: ancestor,
              localJson: here,
              remoteJson: there,
              reason: ModuleWriteReason.merge,
            ),
          ) ??
          merged;
      if (transformed is! String) throw StateError('Asynchronous domain merge');
      final rows = c.split(name, transformed);
      for (final key in {...local.keys, ...remote.keys, ...rows.keys}) {
        overrides[key] = _encode(key, rows[key]);
      }
    }
    return overrides;
  }

  /// Purpose: Run local domain migrations after a successful merge or reviewed resolution.
  /// Inputs: Complete local candidate. Returns: Keys altered by the transformation.
  /// Side effects: Adjusts the candidate before commit. Notes: No file or network reads.
  Set<ReplicaKey> normalizeMerged(ReplicaChanges rows) {
    final c = codec!;
    final changed = <ReplicaKey>{};
    for (final e in c.afterMerge.entries) {
      final before = c.document(e.key, rows);
      if (before == null) continue;
      final after = e.value(before, (name) => c.document(name, rows));
      if (after == before) continue;
      final replacement = c.split(e.key, after);
      for (final key in {
        ...rows.keys.where((k) => k.module == e.key),
        ...replacement.keys,
      }) {
        if (_encode(key, rows[key]) == _encode(key, replacement[key])) continue;
        changed.add(key);
        rows[key] = replacement[key];
      }
    }
    return changed;
  }

  /// Purpose: Validate registered records and gather their image dependencies.
  /// Inputs: Complete business view. Returns: Referenced names.
  /// Side effects: Throws on incomplete or foreign data. Notes: Local-only files are excluded.
  Set<String> validateDocuments(
    ReplicaChanges rows, {
    bool requireImages = true,
  }) {
    final c = codec!;
    if (rows.keys.any(
      (k) => k.module != _images && !c.layout.containsKey(k.module),
    )) {
      throw const FormatException('Foreign module');
    }
    final names = <String>{};
    for (final module in c.registry.modules) {
      final text = c.document(module.moduleId, rows);
      if (text != null) {
        names.addAll(module.referencedImages?.call(text) ?? const {});
      }
    }
    for (final name in names) {
      _checkName(name);
      if (requireImages && rows[Replica.imageKey(name)] == null) {
        throw const FormatException('Missing image reference');
      }
    }
    return names;
  }

  /// Purpose: Repair order metadata after concurrent record additions and removals.
  /// Inputs: Delta inside the active receive transaction. Returns: None.
  /// Side effects: Maintains a readable local view and records changes in this revision.
  /// Notes: True field disagreements and concurrent reordering require review.
  void reconcileDocuments(_Rows delta) {
    if (delta.isEmpty) return;
    final rows = ReplicaChanges.of(snapshot(null).rows);
    final alternatives = <ReplicaKey, ReplicaValue?>{};
    final resolved = <ReplicaKey>{};
    for (final m in codec!.layout.keys) {
      final key = (module: m, id: 'header');
      final old = row(key);
      if (old == null) continue;
      final remote = _decode(old['base']);
      alternatives[key] = remote;
      if (old['conflict'] == 1 &&
          _compatibleOrder(_decode(old['ancestor']), rows[key], remote)) {
        resolved.add(key);
      }
    }
    _repairOrder(codec!, rows, alternatives);
    if (status().conflicts == 0) {
      for (final key in normalizeMerged(rows)) {
        final value = _encode(key, rows[key]);
        db.execute(
          'INSERT INTO items(module,id,value,conflict) VALUES(?,?,?,0) ON CONFLICT(module,id) DO UPDATE SET value=excluded.value',
          [key.module, key.id, value],
        );
        delta[key] = value;
      }
    }
    final needed = validateDocuments(rows, requireImages: false);
    for (final name in needed) {
      final key = Replica.imageKey(name);
      if (rows[key] != null) continue;
      final previous = db.select(
        'SELECT value FROM changes WHERE module=? AND id=? AND value IS NOT NULL ORDER BY rev DESC LIMIT 1',
        [_images, name],
      ).firstOrNull;
      if (previous == null) {
        throw const FormatException('Missing local image during conflict');
      }
      rows[key] = _decode(previous['value']);
    }
    for (final key in rows.keys.where(
      (k) => k.id == 'header' || k.module == _images,
    )) {
      final old = row(key);
      if (old == null) continue;
      if (key.module == _images &&
          !needed.contains(key.id) &&
          old['conflict'] == 0 &&
          status().conflicts == 0) {
        rows[key] = null;
      }
      final value = _encode(key, rows[key]);
      if (old['value'] == value && !resolved.contains(key)) continue;
      db.execute(
        'UPDATE items SET value=?,conflict=?,ancestor=? WHERE module=? AND id=?',
        [
          value,
          resolved.contains(key) ? 0 : old['conflict'],
          resolved.contains(key) ? null : old['ancestor'],
          key.module,
          key.id,
        ],
      );
      delta[key] = value;
    }
    validateDocuments(rows);
  }

  /// Purpose: Read a single registered module at one SQLite revision.
  /// Inputs: File name. Returns: Original JSON shape or null if absent.
  /// Side effects: None. Notes: The SQL query is scoped to the requested module.
  String? document(String name) {
    final module = codec!.registry.byFileName[name]!.moduleId;
    return codec!.document(module, snapshot(module).rows);
  }

  /// Purpose: Save changed modules and referenced assets in one revision.
  /// Inputs: Registered file payloads, supplied media and optional expected revision.
  /// Returns: Committed revision. Side effects: Stages immutable images before committing rows.
  /// Notes: Deletes are explicit, unregistered application files cannot enter a pack.
  int saveDocuments(
    Map<String, String> files,
    Map<String, Uint8List> images,
    int? expected,
    String source,
  ) {
    if (expected != null && expected != revision) {
      throw StateError('Stale revision');
    }
    final c = codec!;
    final changes = <ReplicaKey, ReplicaValue?>{};
    var checkMedia = images.isNotEmpty;
    for (final file in files.entries) {
      final descriptor = c.registry.byFileName[file.key]!;
      final module = descriptor.moduleId;
      final parsed = c.split(module, file.value);
      checkMedia |= descriptor.referencedImages != null;
      for (final row in db.select(
        'SELECT id,value FROM items WHERE module=? AND value IS NOT NULL',
        [module],
      )) {
        final key = (module: module, id: row['id'] as String);
        if (!parsed.containsKey(key)) {
          changes[key] = null;
        } else if (_encode(key, parsed[key]) == row['value']) {
          parsed.remove(key);
        }
      }
      changes.addAll(parsed);
    }
    if (!checkMedia || (changes.isEmpty && images.isEmpty)) {
      return edit(changes, expected, source: source);
    }
    final current = snapshot(_images).rows;
    final names = <String>{};
    for (final m in c.registry.modules) {
      final references = m.referencedImages;
      if (references == null) continue;
      final text = files[m.fileName] ?? document(m.fileName);
      if (text != null) names.addAll(references(text));
    }
    for (final name in names) {
      _checkName(name);
      final key = Replica.imageKey(name);
      final supplied = images[name];
      if (supplied != null) {
        changes[key] = stageImage(supplied);
      } else if (current[key] == null) {
        final file = File(p.join(path, 'view', 'images', name));
        if (source != 'local' ||
            FileSystemEntity.isLinkSync(file.parent.path) ||
            FileSystemEntity.typeSync(file.path, followLinks: false) !=
                FileSystemEntityType.file ||
            file.lengthSync() > _maxObject) {
          throw const FormatException('Missing new image');
        }
        changes[key] = stageImage(file.readAsBytesSync());
      }
    }
    if (status().conflicts == 0) {
      for (final key in current.keys.where(
        (k) => k.module == _images && !names.contains(k.id),
      )) {
        changes[key] = null;
      }
    }
    return edit(changes, expected, source: source);
  }

  /// Purpose: Materialize an immutable source for backup and ZIP export.
  /// Inputs: None. Returns: One revision's registered payloads and images.
  /// Side effects: Verifies asset hashes. Notes: No settings or credentials are exported.
  ReplicaExport exportDocuments() {
    final rows = snapshot(null).rows;
    final names = validateDocuments(rows);
    return (
      documents: {
        for (final m in codec!.registry.modules)
          if (codec!.document(m.moduleId, rows) case final String text)
            m.fileName: text,
      },
      images: {
        for (final name in names) name: image(rows[Replica.imageKey(name)]!),
      },
    );
  }

  /// Purpose: Rebuild image files consumed by Flutter and the profile repository.
  /// Inputs: None. Returns: None. Side effects: Writes only missing or changed cache files.
  /// Notes: An interrupted projection is repeatable from immutable local blobs.
  void projectImages({int? afterRevision}) {
    final dir = Directory(p.join(path, 'view', 'images'))
      ..createSync(recursive: true);
    if (FileSystemEntity.isLinkSync(dir.parent.path) ||
        FileSystemEntity.isLinkSync(dir.path)) {
      throw const FormatException('Linked image view');
    }
    final images = afterRevision == null
        ? snapshot(_images).rows
        : <ReplicaKey, ReplicaValue>{
            for (final item in db.select(
              'SELECT module,id,value FROM items WHERE module=? AND value IS NOT NULL AND id IN (SELECT id FROM changes WHERE module=? AND rev>?)',
              [_images, _images, afterRevision],
            ))
              _key(item): _decode(item['value'])!,
          };
    for (final e in images.entries) {
      _checkName(e.key.id);
      final file = File(p.join(dir.path, e.key.id));
      if (FileSystemEntity.isLinkSync(file.path)) {
        throw const FormatException('Linked image');
      }
      if (file.existsSync() &&
          file.lengthSync() == e.value['bytes'] &&
          sha256BytesHex(file.readAsBytesSync()) == e.value['sha256']) {
        continue;
      }
      final temp = File('${file.path}.${_uuid.v4()}.tmp');
      try {
        temp.writeAsBytesSync(image(e.value), flush: true);
        temp.renameSync(file.path);
      } finally {
        if (temp.existsSync()) temp.deleteSync();
      }
    }
  }
}
