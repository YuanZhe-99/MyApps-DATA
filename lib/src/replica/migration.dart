part of 'replica.dart';

/// Module ID → collection field → stable key columns. Empty columns denote a keyed map.
typedef ReplicaLayout = Map<String, Map<String, List<String>>>;

/// An explicit, read-only bridge from registered data modules into a fresh local replica.
final class ReplicaMigration {
  /// Purpose: Associate application validators and record identity rules.
  /// Inputs: Ordered modules, collection layouts, repeatable list keys and optional validators.
  /// Returns: A lossless import and export codec.
  /// Side effects: Checks that every module has an explicit layout.
  /// Notes: An empty layout is appropriate for a singleton settings document.
  ReplicaMigration(
    this.registry,
    this.layout, {
    this.validateImport = const {},
    this.inlineOnDuplicate = const {},
    this.concurrentMerges = const {},
    this.afterMerge = const {},
  }) {
    if (layout.length != registry.modules.length ||
        !layout.keys.toSet().containsAll(registry.byModuleId.keys) ||
        layout.containsKey(_images) ||
        !layout.keys.toSet().containsAll({
          ...validateImport.keys,
          ...concurrentMerges,
          ...afterMerge.keys,
        })) {
      throw ArgumentError('Incomplete module layout');
    }
    for (final (module, field) in inlineOnDuplicate) {
      if (layout[module]?[field]?.isNotEmpty != true) {
        throw ArgumentError('Expected a declared keyed list');
      }
    }
    for (final module in registry.modules) {
      _checkName(module.fileName);
    }
  }

  final ModuleRegistry registry;
  final ReplicaLayout layout;
  final Map<String, ModuleValidator> validateImport;

  /// Grouping keys that can legitimately repeat. A collision keeps this one
  /// list in the original document fields, including order and all extensions.
  final Set<(String, String)> inlineOnDuplicate;

  /// Pure domain-specific merges that can run inside the writer isolate.
  final Set<String> concurrentMerges;

  /// Transformations may read related documents at the same transaction revision.
  final Map<String, String Function(String, String? Function(String))>
  afterMerge;

  /// Purpose: Convert one validated legacy module into independent keyed records.
  /// Inputs: Registered module ID and complete legacy JSON.
  /// Returns: Records plus a small header preserving extensions and list order.
  /// Side effects: Calls the application validator.
  /// Notes: Keep existing tuple IDs for unique lists. Only declared lists may repeat keys.
  ReplicaChanges split(String module, String source) {
    final descriptor = registry.byModuleId[module]!;
    validateImport[module]?.call(source);
    descriptor.validate(source);
    final remaining = jsonDecode(source) as ReplicaValue;
    final order = <String, List<String>>{};
    final records = <ReplicaKey, ReplicaValue?>{};
    for (final field in layout[module]!.entries) {
      final name = field.key;
      if (remaining[name] == null) continue;
      final collection = remaining.remove(name);
      final ids = order[name] = <String>[];
      if (field.value.isEmpty) {
        for (final e in (collection as ReplicaValue).entries) {
          if (e.key.trim().isEmpty) {
            throw const FormatException('Empty dictionary key');
          }
          final id = jsonEncode([name, e.key]);
          ids.add(id);
          records[(module: module, id: id)] = e.value as ReplicaValue;
        }
      } else {
        var inline = false;
        for (final item in (collection as List).cast<ReplicaValue>()) {
          final tuple = [for (final column in field.value) item[column]];
          if (tuple.any((value) => value is! String || value.trim().isEmpty)) {
            throw const FormatException('Missing record key');
          }
          if (inline) continue;
          final id = jsonEncode([name, ...tuple]);
          final key = (module: module, id: id);
          if (records.containsKey(key)) {
            if (!inlineOnDuplicate.contains((module, name))) {
              throw const FormatException('Duplicate record key');
            }
            // Preserve the original array as one value. Neither the position
            // nor any other mutable attribute becomes a synthetic identity.
            for (final prior in ids) {
              records.remove((module: module, id: prior));
            }
            order.remove(name);
            remaining[name] = collection;
            inline = true;
            continue;
          }
          ids.add(id);
          records[key] = item;
        }
      }
    }
    records[(module: module, id: 'header')] = {
      'fields': remaining,
      'order': order,
    };
    return records;
  }

  /// Purpose: Rebuild a registered document for compatibility exports and validation.
  /// Inputs: Module ID and a consistent snapshot.
  /// Returns: Validated JSON, or null if the module is absent.
  /// Side effects: Runs application validation.
  /// Notes: Rejects missing references, orphan rows and invalid key changes.
  String? document(String module, ReplicaChanges rows) {
    final entries = {
      for (final e in rows.entries)
        if (e.key.module == module && e.value != null) e.key.id: e.value!,
    };
    if (entries.isEmpty) return null;
    final header = entries.remove('header');
    if (header == null) throw const FormatException('Missing document header');
    final result = Map<String, Object?>.of(header['fields'] as ReplicaValue);
    for (final field in (header['order'] as ReplicaValue).entries) {
      final columns = layout[module]![field.key];
      if (columns == null || result.containsKey(field.key)) {
        throw const FormatException('Invalid collection');
      }
      final items = <ReplicaValue>[];
      final dictionary = <String, ReplicaValue>{};
      for (final id in (field.value as List).cast<String>()) {
        final row = entries.remove(id);
        if (row == null) throw const FormatException('Missing record');
        final parts = jsonDecode(id) as List;
        if (parts.length < 2 || parts.first != field.key) {
          throw const FormatException('Invalid record key');
        }
        if (columns.isEmpty) {
          if (parts.length != 2 || dictionary.containsKey(parts[1])) {
            throw const FormatException('Duplicate map key');
          }
          dictionary[parts[1] as String] = row;
        } else {
          if (jsonEncode([field.key, for (final c in columns) row[c]]) != id) {
            throw const FormatException('Record identity changed');
          }
          items.add(row);
        }
      }
      result[field.key] = columns.isEmpty ? dictionary : items;
    }
    if (entries.isNotEmpty) throw const FormatException('Orphan records');
    final text = const JsonEncoder.withIndent('  ').convert(result);
    validateImport[module]?.call(text);
    registry.byModuleId[module]!.validate(text);
    return text;
  }

  /// Purpose: Import one reviewed, stable source into an unbound, empty database.
  /// Inputs: Target, registered file reader, referenced-image reader and final quiescence check.
  /// Returns: Local import revision.
  /// Side effects: Reads the source twice, stages immutable images and commits once.
  /// Notes: Hold the application's writer gate while importing. Missing data is not a deletion.
  Future<int> importInto(
    Replica target, {
    required Future<String?> Function(String name) readModule,
    required Future<Uint8List> Function(String name) readImage,
    Future<void> Function()? beforeCommit,
    bool allowEmpty = false,
  }) => target._guard(() async {
    final status = await target.status();
    if (status.revision != 0 || status.dataset != null || status.publishing) {
      throw StateError('Migration requires a fresh candidate');
    }
    final snapshot = <String, String?>{};
    final changes = <ReplicaKey, ReplicaValue?>{};
    final images = <String>{};
    for (final module in registry.modules) {
      final text = await readModule(module.fileName);
      snapshot[module.fileName] = text == null ? null : sha256Hex(text);
      if (text == null) continue;
      final rows = split(module.moduleId, text);
      final rebuilt = document(module.moduleId, rows)!;
      if (canonicalJsonEncode(jsonDecode(text)) !=
          canonicalJsonEncode(jsonDecode(rebuilt))) {
        throw const FormatException('Lossy conversion');
      }
      changes.addAll(rows);
      images.addAll(module.referencedImages?.call(text) ?? const {});
    }
    if (!allowEmpty && changes.isEmpty) {
      throw StateError('No registered source data');
    }
    for (final name in images) {
      _checkName(name);
      changes[Replica.imageKey(name)] = await target.stageImage(
        await readImage(name),
      );
    }
    for (final entry in snapshot.entries) {
      final after = await readModule(entry.key);
      if ((after == null ? null : sha256Hex(after)) != entry.value) {
        throw StateError('Source changed');
      }
    }
    for (final name in images) {
      if (sha256BytesHex(await readImage(name)) !=
          changes[Replica.imageKey(name)]!['sha256']) {
        throw StateError('Source image changed');
      }
    }
    await beforeCommit?.call();
    return target.commit(changes, expectedRevision: 0);
  });

  /// Purpose: Read only allowlisted legacy files from an application directory.
  /// Inputs: Empty candidate and the current local storage root.
  /// Returns: Imported revision.
  /// Side effects: Reads legacy data without moving or rewriting it.
  /// Notes: Symlinks and inaccessible files fail closed.
  Future<int> fromDirectory(
    Replica target,
    Directory source, {
    bool allowEmpty = false,
  }) => importInto(
    target,
    allowEmpty: allowEmpty,
    readModule: (name) async {
      final file = File(p.join(source.path, name));
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return null;
      if (type != FileSystemEntityType.file) {
        throw const FormatException('Invalid module file');
      }
      return file.readAsString();
    },
    readImage: (name) async {
      final dir = p.join(source.path, 'images');
      final file = File(p.join(dir, name));
      if (await FileSystemEntity.type(dir, followLinks: false) !=
              FileSystemEntityType.directory ||
          await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() > _maxObject) {
        throw const FormatException('Invalid image file');
      }
      return file.readAsBytes();
    },
  );

  /// Purpose: Read the old application root once on explicit migration consent.
  /// Inputs: Empty candidate, selected endpoint, current device privacy gate and optional transport.
  /// Returns: A complete imported revision or a failure without publishing.
  /// Side effects: GET requests for registered files, referenced images and the old lock only.
  /// Notes: Never creates a directory or acquires a legacy lock. Distinguish an empty folder from a lock.
  Future<int> fromLegacyCloud(
    Replica target,
    WebDAVConfig config, {
    required Future<bool> Function() authorized,
    http.Client? client,
  }) async {
    if (!await authorized()) throw StateError('WebDAV authorization required');
    final httpClient = client ?? http.Client();
    try {
      final dav = _Dav(config, httpClient, SyncCancellationToken());
      Future<Uint8List?> read(String path) async {
        final response = await dav.request(
          'GET',
          path,
          legacyRead: true,
          accept: const {200, 404},
          limit: _maxObject,
        );
        return response.status == 404 ? null : response.bytes;
      }

      Future<void> checkLock() async {
        if (await read(WebDavClient.lockFileName) != null) {
          throw ReplicaSetupException(ReplicaSetupIssue.legacyBusy);
        }
      }

      var present = false;
      return await importInto(
        target,
        readModule: (name) async {
          if (name == registry.modules.first.fileName) await checkLock();
          final bytes = await read(name);
          present |= bytes != null;
          if (!present && name == registry.modules.last.fileName) {
            throw ReplicaSetupException(ReplicaSetupIssue.legacyEmpty);
          }
          return bytes == null ? null : utf8.decode(bytes);
        },
        readImage: (name) async =>
            await read('images/$name') ??
            (throw const FormatException('Missing legacy image')),
        beforeCommit: checkLock,
      );
    } finally {
      if (client == null) httpClient.close();
    }
  }

  /// Purpose: Import a legacy inline or blob-backed bundle without touching the live store.
  /// Inputs: Empty candidate and selected legacy backup file.
  /// Returns: Imported local revision.
  /// Side effects: Reads allowlisted module strings and referenced images only.
  /// Notes: Unknown backup generations are rejected.
  Future<int> fromBackup(Replica target, File bundle) async {
    final data = jsonDecode(await bundle.readAsString()) as ReplicaValue;
    final format = data['_backupFormat'] ?? 1;
    if (format != 1 && format != 2) {
      throw const FormatException('Unknown backup format');
    }
    return importInto(
      target,
      readModule: (name) async => data[name] as String?,
      readImage: (name) async {
        final source =
            data[format == 2 ? '_imageRefs' : '_images'] as ReplicaValue;
        final value = (source['images/$name'] ?? source[name]) as String;
        if (format == 1) return base64Decode(value);
        _checkName(value);
        return _verified(
          File(p.join(bundle.parent.path, 'blobs', value)),
          p.basenameWithoutExtension(value),
        );
      },
    );
  }
}
