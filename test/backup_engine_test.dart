import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:myapps_data/myapps_data.dart';
import 'package:path/path.dart' as p;

class _TestStorage implements StorageAdapter {
  _TestStorage(this.directory);

  final Directory directory;
  Map<String, dynamic> config = {};

  @override
  Future<Directory> getAppDir() async => directory;

  @override
  Future<Map<String, dynamic>> readConfig() async => Map.of(config);

  @override
  Future<void> writeConfig(Map<String, dynamic> config) async {
    this.config = Map.of(config);
  }
}

class _MutableClock {
  DateTime now = DateTime(2026, 7, 24, 12);

  DateTime call() => now;
}

DataModule _module(
  String fileName,
  String moduleId, {
  ModuleValidator? validate,
}) {
  return DataModule(
    fileName: fileName,
    moduleId: moduleId,
    validate: validate ?? (raw) => jsonDecode(raw),
    merge:
        ({
          required String localJson,
          required String remoteJson,
          required String? baseJson,
          required bool autoResolve,
        }) => ModuleMergeOutcome(mergedJson: remoteJson),
  );
}

void main() {
  late Directory directory;
  late _TestStorage storage;
  late _MutableClock clock;

  BackupEngine engine({bool syntheticImagesModule = false}) {
    return BackupEngine(
      storage: storage,
      modules: ModuleRegistry([
        _module('a_data.json', 'a'),
        _module('b_data.json', 'b'),
      ]),
      defaultRemotePath: '/MyApp',
      syntheticImagesModule: syntheticImagesModule,
      clock: clock.call,
    );
  }

  Directory backupDir() => Directory(p.join(directory.path, 'backups'));
  Directory blobDir() => Directory(p.join(directory.path, 'backups', 'blobs'));

  List<File> points() {
    final dir = Directory(p.join(backupDir().path, 'timeline-v3', 'points'));
    return dir.existsSync() ? dir.listSync().whereType<File>().toList() : [];
  }

  // Standalone bundles are read-only compatibility fixtures.
  Future<File> historicalBundle() async {
    await blobDir().create(recursive: true);
    final bytes = utf8.encode('image-bytes');
    final blob = '${sha256.convert(bytes)}.png';
    await File(p.join(blobDir().path, blob)).writeAsBytes(bytes);
    final stamp = clock.now.second.toString().padLeft(2, '0');
    return File(
      p.join(backupDir().path, 'backup_20260724_1200$stamp.json'),
    ).writeAsString(
      jsonEncode({
        '_backupFormat': 2,
        'a_data.json': jsonEncode({'items': 1}),
        '_imageRefs': {'images/cover.png': blob},
      }),
    );
  }

  List<File> blobs() {
    final dir = blobDir();
    if (!dir.existsSync()) return [];
    return dir.listSync().whereType<File>().toList();
  }

  Future<void> writeData(String name, Object json) async {
    await File(p.join(directory.path, name)).writeAsString(jsonEncode(json));
  }

  Future<void> writeImage(String name, List<int> bytes) async {
    final file = File(p.join(directory.path, 'images', name));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
  }

  Future<void> ageBlobs(Duration age) async {
    for (final blob in blobs()) {
      await blob.setLastModified(clock.now.subtract(age));
    }
  }

  Future<void> writeWebDavConfig({bool autoSync = true}) async {
    await File(p.join(directory.path, 'webdav_config.json')).writeAsString(
      jsonEncode(
        WebDAVConfig(
          serverUrl: 'https://x.test',
          username: 'u',
          password: 'p',
          remotePath: '/MyApp',
          autoSync: autoSync,
        ).toJson(),
      ),
    );
  }

  bool readAutoSync() {
    final raw = File(
      p.join(directory.path, 'webdav_config.json'),
    ).readAsStringSync();
    return (jsonDecode(raw) as Map<String, dynamic>)['autoSync'] as bool;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('backup_engine_test');
    storage = _TestStorage(directory);
    clock = _MutableClock();
  });

  tearDown(() async {
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  });

  group('default file timeline', () {
    late BackupEngine service;
    setUp(() {
      final modules = ModuleRegistry([
        DataModule(
          fileName: 'a_data.json',
          moduleId: 'a',
          validate: (raw) => jsonDecode(raw),
          referencedImages: (_) => {'cover.svg'},
          merge:
              ({
                required localJson,
                required remoteJson,
                required baseJson,
                required autoResolve,
              }) => throw UnimplementedError(),
        ),
        _module('b_data.json', 'b'),
      ]);
      service = BackupEngine(
        storage: storage,
        modules: modules,
        defaultRemotePath: '/App',
        clock: clock.call,
        timeline: ModuleTimeline(
          'app',
          ReplicaMigration(modules, const {
            'a': {
              'records': ['id'],
            },
            'b': {},
          }),
        ),
      );
    });

    Future<void> save(int value) async {
      await writeData('a_data.json', {
        'records': [
          {'id': 'x', 'n': value},
          {'id': 'y', 'n': 8},
        ],
      });
      clock.now = clock.now.add(const Duration(seconds: 1));
    }

    List<String> chain(File f) =>
        (jsonDecode(f.readAsStringSync())['chain'] as List).cast<String>();

    test(
      'A → B → C → D folds a middle deletion and then the oldest point into its child',
      () async {
        await writeImage('cover.svg', [1]);
        await save(1);
        final a = (await service.createBackup())!;
        await save(2);
        await writeImage('cover.svg', [2]);
        final b = (await service.createBackup())!;
        await writeData('a_data.json', {
          'records': [
            {'id': 'x', 'n': 2, 'extra': true},
          ],
        });
        clock.now = clock.now.add(const Duration(seconds: 1));
        final c = (await service.createBackup())!;
        final created = clock.now;
        await save(4);
        final d = (await service.createBackup())!;
        final original = chain(d);
        expect(original, hasLength(4));
        final packs = Directory(p.join(a.parent.parent.path, 'packs'));
        await service.deleteBackup(b);
        final middle = await service.listBackups();
        expect(middle, hasLength(3));
        expect(middle[1].date, created);
        expect(chain(middle[1].file), hasLength(2));
        expect(chain(middle.first.file), [
          ...chain(middle[1].file),
          original.last,
        ]);
        expect(packs.listSync(), hasLength(3));
        expect(File(p.join(packs.path, original[1])).existsSync(), isFalse);
        await service.deleteBackup(a);
        final survivors = await service.listBackups();
        expect(survivors, hasLength(2));
        expect(chain(survivors.last.file), hasLength(1));
        expect(chain(survivors.first.file), [
          ...chain(survivors.last.file),
          original.last,
        ]);
        expect(packs.listSync(), hasLength(2));
        expect(
          Directory(p.join(packs.parent.path, 'blobs')).listSync(),
          hasLength(1),
        );
        expect((await service.createBackup())!.path, survivors.first.file.path);
        expect((await service.restoreBackup(c)).ok, isTrue);
        expect(
          jsonDecode(
            File(p.join(directory.path, 'a_data.json')).readAsStringSync(),
          )['records'],
          [
            {'id': 'x', 'n': 2, 'extra': true},
          ],
        );
        expect((await service.restoreBackup(d)).ok, isTrue);
        expect(
          jsonDecode(
            File(p.join(directory.path, 'a_data.json')).readAsStringSync(),
          )['records'],
          hasLength(2),
        );
      },
    );

    test(
      'a failed descendant rewrite rolls back the staged checkpoint',
      () async {
        await writeImage('cover.svg', [1]);
        for (var i = 1; i <= 3; i++) {
          await save(i);
          await service.createBackup();
        }
        final history = await service.listBackups();
        final current = history.first.file;
        final timeline = current.parent.parent;
        final packs = Directory(p.join(timeline.path, 'packs'));
        final originals = packs.listSync().map((e) => e.path).toSet();
        // Derive the replacement name on a disposable copy, then obstruct only
        // the last manifest in the original. The first replacement is writable.
        final copy = Directory(p.join(directory.path, 'copy'));
        final copyRoot = p.join(copy.path, 'backups', 'timeline-v3');
        for (final subdir in ['points', 'packs', 'blobs']) {
          await Directory(p.join(copyRoot, subdir)).create(recursive: true);
          for (final file in Directory(
            p.join(timeline.path, subdir),
          ).listSync().whereType<File>()) {
            await file.copy(p.join(copyRoot, subdir, p.basename(file.path)));
          }
        }
        final archive = service.timeline;
        await archive.delete(copy, (await archive.list(copy)).last.file);
        final name = p.basename((await archive.list(copy)).first.file.path);
        final obstruction = await Directory(
          p.join(current.parent.path, name),
        ).create();
        await expectLater(
          service.deleteBackup(history.last.file),
          throwsA(isA<FileSystemException>()),
        );
        expect(
          points().map((e) => e.path).toSet(),
          history.map((e) => e.file.path).toSet(),
        );
        expect(packs.listSync().map((e) => e.path).toSet(), originals);
        await obstruction.delete();
        await service.deleteBackup(history.last.file);
        expect(await service.getBackupModules(current), ['a']);
        expect(points(), hasLength(2));
      },
    );

    test(
      'a damaged descendant blocks deletion and leaves originals untouched',
      () async {
        await writeImage('cover.svg', [1]);
        await save(1);
        final a = (await service.createBackup())!;
        await save(2);
        final b = (await service.createBackup())!;
        final path = p.join(b.parent.parent.path, 'packs', chain(b).last);
        await File(path).writeAsBytes([8]);
        await expectLater(service.deleteBackup(a), throwsFormatException);
        expect(points(), hasLength(2));
        expect(await service.getBackupModules(a), ['a']);
        await service.deleteBackup(b);
        expect(points().single.path, a.path);
      },
    );

    test(
      'retention folds multiple expired points even on an unchanged capture',
      () async {
        await writeImage('cover.svg', [1]);
        for (var i = 0; i < 4; i++) {
          await save(i);
          await service.createBackup();
          clock.now = clock.now.add(const Duration(days: 1));
        }
        service.retentionDays = 2;
        final kept = (await service.createBackup())!;
        final list = await service.listBackups();
        expect(list.single.file.path, kept.path);
        expect(chain(kept), hasLength(1));
        expect(await service.getBackupModules(kept), ['a']);
      },
    );

    test(
      'mixed history, deduplicated points, shared dependencies and safe restore',
      () async {
        await save(1);
        await writeData('b_data.json', {'untouched': 1});
        await writeImage('cover.svg', [1, 2, 3]);
        await writeImage('orphan.svg', [9]);
        final full = await historicalBundle();
        storage.config['incrementalBackupEnabled'] = false;
        await service.loadSettings();
        await service.saveSettings();
        expect(storage.config.containsKey('incrementalBackupEnabled'), isFalse);
        final initial = (await service.createBackup())!;
        expect((await service.createBackup())!.path, initial.path);
        await save(2);
        final middle = (await service.createBackup())!;
        await save(3);
        final latest = (await service.createBackup())!;
        expect((await service.listBackups()).first.changedRecords, 1);
        expect(await service.getBackupModules(latest), ['a', 'b']);
        await service.deleteBackup(middle);
        await service.deleteBackup(initial);
        expect(await full.exists(), isTrue);
        expect((await service.listBackups()), hasLength(2));
        await save(4);
        await writeData('b_data.json', {'untouched': 7});
        await writeImage('cover.svg', [6]);
        await writeWebDavConfig();
        final restored = await service.restoreBackup(latest, moduleKeys: {'a'});
        expect(restored.ok, isTrue);
        expect(readAutoSync(), isFalse);
        expect(
          jsonDecode(
            await File(p.join(directory.path, 'a_data.json')).readAsString(),
          )['records'][0]['n'],
          3,
        );
        expect(
          jsonDecode(
            await File(p.join(directory.path, 'b_data.json')).readAsString(),
          ),
          {'untouched': 7},
        );
        expect(
          await File(
            p.join(directory.path, 'images', 'cover.svg'),
          ).readAsBytes(),
          [1, 2, 3],
        );
        final folder = Directory(
          p.join(directory.path, 'backups', 'timeline-v3', 'blobs'),
        );
        expect(folder.listSync(), hasLength(2));
        final protection = (await service.listBackups()).singleWhere(
          (item) => item.beforeRestore,
        );
        await service.deleteBackup(latest);
        expect(folder.listSync(), hasLength(1));
        expect(await service.getBackupModules(protection.file), ['a', 'b']);
        expect(protection.beforeRestore, isTrue);
        await service.deleteBackup(protection.file);
        expect(folder.listSync(), isEmpty);
        expect(blobs(), hasLength(1));
      },
    );

    test(
      'expired manifests leave retained points restorable and missing images fail closed',
      () async {
        await save(1);
        await writeImage('cover.svg', [1, 2]);
        service.retentionDays = 1;
        final old = (await service.createBackup())!;
        clock.now = clock.now.add(const Duration(days: 2));
        await save(2);
        final latest = (await service.createBackup())!;
        expect(await old.exists(), isFalse);
        expect(await service.getBackupModules(latest), ['a']);
        await save(3);
        await writeWebDavConfig();
        final dir = Directory(
          p.join(directory.path, 'backups', 'timeline-v3', 'blobs'),
        );
        await dir.listSync().single.delete();
        final result = await service.restoreBackup(latest);
        expect(result.ok, isFalse);
        expect(result.wroteAnything, isFalse);
        expect(readAutoSync(), isTrue);
        expect(
          jsonDecode(
            await File(p.join(directory.path, 'a_data.json')).readAsString(),
          )['records'][0]['n'],
          3,
        );
      },
    );
  });

  group('createBackup', () {
    test(
      'writes only timeline points even without an explicit row layout',
      () async {
        await writeData('a_data.json', {'items': 1});
        await writeData('b_data.json', {'items': 2});
        final service = engine();
        final file = (await service.createBackup())!;
        expect(
          jsonDecode(await file.readAsString())['format'],
          BackupEngine.formatVersion,
        );
        expect(points().single.path, file.path);
        expect((await service.createBackup())!.path, file.path);
        expect(await service.getBackupModules(file), ['a', 'b']);
        expect(backupDir().listSync().whereType<File>(), isEmpty);
        expect(blobDir().existsSync(), isFalse);
      },
    );

    test('skips absent modules and refuses empty or invalid sources', () async {
      expect(await engine().createBackup(), isNull);
      await writeData('a_data.json', {'items': 1});
      final file = (await engine().createBackup())!;
      expect(await engine().getBackupModules(file), ['a']);
      await File(p.join(directory.path, 'a_data.json')).writeAsString('{');
      expect(await engine().createBackup(), isNull);
      expect(points(), hasLength(1));
      expect(backupDir().listSync().whereType<File>(), isEmpty);
    });
  });

  group('blob GC', () {
    test('keeps blob referenced by a remaining backup', () async {
      await writeData('a_data.json', {'items': 1});
      final first = await historicalBundle();
      clock.now = clock.now.add(const Duration(seconds: 1));
      await historicalBundle();
      await ageBlobs(const Duration(hours: 1));

      await engine().deleteBackup(first);

      expect(blobs(), hasLength(1));
    });

    test('collects blob once no backup references it', () async {
      await writeData('a_data.json', {'items': 1});
      final first = await historicalBundle();
      clock.now = clock.now.add(const Duration(seconds: 1));
      final second = await historicalBundle();
      await ageBlobs(const Duration(hours: 1));

      await engine().deleteBackup(first);
      await engine().deleteBackup(second);

      expect(blobs(), isEmpty);
    });

    test('aborts the whole pass when any bundle is unparseable', () async {
      await writeData('a_data.json', {'items': 1});
      final good = await historicalBundle();
      final corrupt = File(
        p.join(backupDir().path, 'backup_20260724_120100.json'),
      );
      await corrupt.writeAsString('{not json');
      await ageBlobs(const Duration(hours: 1));

      await engine().deleteBackup(good);

      expect(blobs(), hasLength(1));
    });

    test('never collects blobs younger than the grace window', () async {
      await writeData('a_data.json', {'items': 1});
      final backup = await historicalBundle();
      await ageBlobs(const Duration(minutes: 5));

      await engine().deleteBackup(backup);

      expect(blobs(), hasLength(1));
    });
  });

  group('retention', () {
    test('expires old points and preserves the current checkpoint', () async {
      await writeData('a_data.json', {'items': 1});
      final old = (await engine().createBackup())!;

      clock.now = clock.now.add(const Duration(days: 10));
      await writeData('a_data.json', {'items': 2});
      final instance = engine()..retentionDays = 7;
      final fresh = (await instance.createBackup())!;

      expect(await old.exists(), isFalse);
      expect(await fresh.exists(), isTrue);
    });

    test(
      'expired bundles are deleted by filename stamp even if corrupt',
      () async {
        await writeData('a_data.json', {'items': 1});
        await backupDir().create(recursive: true);
        final corruptOld = File(
          p.join(backupDir().path, 'backup_20200101_000000.json'),
        );
        await corruptOld.writeAsString('{not json');
        final recent = File(
          p.join(backupDir().path, 'backup_20260720_000000.json'),
        );
        await recent.writeAsString('{not json either');

        final instance = engine()..retentionDays = 7;
        final fresh = (await instance.createBackup())!;

        expect(await corruptOld.exists(), isFalse);
        expect(await recent.exists(), isTrue); // inside the window
        expect(await fresh.exists(), isTrue);
      },
    );

    test('a failing retention delete never hides the new backup', () async {
      await writeData('a_data.json', {'items': 1});
      await backupDir().create(recursive: true);
      final locked = File(
        p.join(backupDir().path, 'backup_20200101_000000.json'),
      );
      await locked.writeAsString('{}');
      // An open handle makes the delete fail on Windows; on other platforms
      // the delete may succeed, which is fine: the contract under test is that
      // createBackup still reports the file it wrote.
      final handle = await locked.open(mode: FileMode.append);
      try {
        final instance = engine()..retentionDays = 7;
        final fresh = await instance.createBackup();

        expect(fresh, isNotNull);
        expect(await fresh!.exists(), isTrue);
      } finally {
        await handle.close();
      }
    });

    test('retentionDays 0 keeps backups forever', () async {
      await writeData('a_data.json', {'items': 1});
      final old = (await engine().createBackup())!;

      clock.now = clock.now.add(const Duration(days: 3650));
      await engine().createBackup();

      expect(await old.exists(), isTrue);
    });
  });

  group('listBackups', () {
    test('sorts newest first and flags corrupt bundles', () async {
      await writeData('a_data.json', {'items': 1});
      await engine().createBackup();
      clock.now = clock.now.add(const Duration(seconds: 1));
      await writeData('a_data.json', {'items': 2});
      await engine().createBackup();
      final corrupt = File(
        p.join(backupDir().path, 'backup_20260724_115900.json'),
      );
      await corrupt.writeAsString('{not json');

      final list = await engine().listBackups();

      expect(list, hasLength(3));
      expect(list.first.date.isAfter(list[1].date), isTrue);
      expect(list.where((b) => b.corrupt), hasLength(1));
      expect(list.first.corrupt, isFalse);
    });

    test('adds referenced blob sizes to the displayed size', () async {
      await writeData('a_data.json', {'items': 1});
      final file = await historicalBundle();

      final list = await engine().listBackups();

      expect(list, hasLength(1));
      expect(
        list.single.sizeBytes,
        await file.length() + utf8.encode('image-bytes').length,
      );
    });

    test('falls back to mtime when the filename stamp is malformed', () async {
      final weird = File(p.join(backupDir().path, 'backup_not-a-date.json'));
      await weird.parent.create(recursive: true);
      await weird.writeAsString(jsonEncode({'_backupFormat': 2}));

      final list = await engine().listBackups();

      expect(list, hasLength(1));
      expect(list.single.date, (await weird.stat()).modified);
    });
  });

  group('getBackupModules', () {
    test('returns present module ids in registry order', () async {
      await writeData('b_data.json', {'items': 2});
      await writeData('a_data.json', {'items': 1});
      final file = (await engine().createBackup())!;

      expect(await engine().getBackupModules(file), ['a', 'b']);
    });

    test('appends synthetic images module only when enabled', () async {
      await writeData('a_data.json', {'items': 1});
      final file = await historicalBundle();

      expect(await engine().getBackupModules(file), ['a']);
      expect(await engine(syntheticImagesModule: true).getBackupModules(file), [
        'a',
        'images',
      ]);
    });

    test('returns empty list for unparseable bundles', () async {
      final file = File(p.join(directory.path, 'broken.json'));
      await file.writeAsString('{not json');

      expect(await engine().getBackupModules(file), isEmpty);
    });
  });

  group('restoreBackup', () {
    Future<File> makeBundle(Map<String, dynamic> bundle) async {
      final file = File(p.join(directory.path, 'restore_source.json'));
      await file.writeAsString(jsonEncode(bundle));
      return file;
    }

    test('restores module files and v2 blob images', () async {
      await writeData('a_data.json', {'items': 1});
      final backup = await historicalBundle();
      await File(p.join(directory.path, 'a_data.json')).delete();
      expect(
        File(p.join(directory.path, 'images', 'cover.png')).existsSync(),
        isFalse,
      );

      final result = await engine().restoreBackup(backup);

      expect(result.ok, isTrue);
      expect(result.wroteAnything, isTrue);
      expect(result.missingImages, 0);
      expect(
        jsonDecode(
          await File(p.join(directory.path, 'a_data.json')).readAsString(),
        ),
        {'items': 1},
      );
      expect(
        await File(p.join(directory.path, 'images', 'cover.png')).readAsBytes(),
        utf8.encode('image-bytes'),
      );
    });

    test('validation failure aborts before writing anything', () async {
      await writeData('a_data.json', {'original': true});
      final validating = BackupEngine(
        storage: storage,
        modules: ModuleRegistry([
          _module('a_data.json', 'a'),
          _module(
            'b_data.json',
            'b',
            validate: (raw) =>
                throw DataFileValidationException('b_data.json', 'bad'),
          ),
        ]),
        defaultRemotePath: '/MyApp',
        clock: clock.call,
      );
      final bundle = await makeBundle({
        '_backupFormat': 2,
        'a_data.json': jsonEncode({'items': 1}),
        'b_data.json': jsonEncode({'items': 2}),
      });

      final result = await validating.restoreBackup(bundle);

      expect(result.ok, isFalse);
      expect(result.wroteAnything, isFalse);
      expect(
        jsonDecode(
          await File(p.join(directory.path, 'a_data.json')).readAsString(),
        ),
        {'original': true},
      );
      expect(
        await File(p.join(directory.path, 'b_data.json')).exists(),
        isFalse,
      );
    });

    test('restores only the selected modules', () async {
      await writeData('a_data.json', {'items': 1});
      await writeData('b_data.json', {'items': 2});
      final backup = (await engine().createBackup())!;
      await File(p.join(directory.path, 'a_data.json')).delete();
      await File(p.join(directory.path, 'b_data.json')).delete();

      final result = await engine().restoreBackup(backup, moduleKeys: {'b'});

      expect(result.ok, isTrue);
      expect(
        await File(p.join(directory.path, 'a_data.json')).exists(),
        isFalse,
      );
      expect(
        await File(p.join(directory.path, 'b_data.json')).exists(),
        isTrue,
      );
    });

    test('counts missing blobs without failing the restore', () async {
      final bundle = await makeBundle({
        '_backupFormat': 2,
        'a_data.json': jsonEncode({'items': 1}),
        '_imageRefs': {'images/gone.png': '${'0' * 64}.png'},
      });

      final result = await engine().restoreBackup(bundle);

      expect(result.ok, isTrue);
      expect(result.missingImages, 1);
      expect(
        await File(p.join(directory.path, 'images', 'gone.png')).exists(),
        isFalse,
      );
    });

    test(
      'restores legacy v1 inline base64 images with tolerant keys',
      () async {
        final bundle = await makeBundle({
          'a_data.json': jsonEncode({'items': 1}),
          '_images': {
            'images/prefixed.png': base64Encode(utf8.encode('one')),
            'bare.png': base64Encode(utf8.encode('two')),
          },
        });

        final result = await engine().restoreBackup(bundle);

        expect(result.ok, isTrue);
        expect(
          await File(
            p.join(directory.path, 'images', 'prefixed.png'),
          ).readAsBytes(),
          utf8.encode('one'),
        );
        expect(
          await File(
            p.join(directory.path, 'images', 'bare.png'),
          ).readAsBytes(),
          utf8.encode('two'),
        );
      },
    );

    test('rejects traversal, nested, and absolute image keys', () async {
      final payload = base64Encode(utf8.encode('x'));
      final bundle = await makeBundle({
        '_images': {
          '..\\escape.txt': payload,
          'images/../collapsed.png': payload,
          'nested/inner.png': payload,
          '/abs/x.png': payload,
          'C:\\abs\\y.png': payload,
        },
      });

      final result = await engine().restoreBackup(bundle);

      expect(result.ok, isTrue);
      expect(
        await File(p.join(directory.path, 'escape.txt')).exists(),
        isFalse,
      );
      final imagesDir = Directory(p.join(directory.path, 'images'));
      final written = (await imagesDir.exists())
          ? await imagesDir.list().map((e) => p.basename(e.path)).toList()
          : <String>[];
      // `images/../collapsed.png` normalizes to a bare basename before
      // sanitization, matching MyDevice's tolerant `_safeImageBasename`;
      // every other crafted key is rejected.
      expect(written, ['collapsed.png']);
    });

    test('corrupt bundle fails without writing anything', () async {
      await writeData('a_data.json', {'original': true});
      final file = File(p.join(directory.path, 'broken.json'));
      await file.writeAsString('{not json');

      final result = await engine().restoreBackup(file);

      expect(result.ok, isFalse);
      expect(result.wroteAnything, isFalse);
      expect(
        jsonDecode(
          await File(p.join(directory.path, 'a_data.json')).readAsString(),
        ),
        {'original': true},
      );
    });

    test('non-string module payload fails without writing anything', () async {
      final bundle = await makeBundle({'_backupFormat': 2, 'a_data.json': 42});

      final result = await engine().restoreBackup(bundle);

      expect(result.ok, isFalse);
      expect(result.wroteAnything, isFalse);
    });

    group('synthetic images module', () {
      test('gates image restore on the images module selection', () async {
        await writeData('a_data.json', {'items': 1});
        final backup = await historicalBundle();
        expect(
          File(p.join(directory.path, 'images', 'cover.png')).existsSync(),
          isFalse,
        );

        final withoutImages = await engine(
          syntheticImagesModule: true,
        ).restoreBackup(backup, moduleKeys: {'a'});
        expect(withoutImages.ok, isTrue);
        expect(
          await File(p.join(directory.path, 'images', 'cover.png')).exists(),
          isFalse,
        );

        final withImages = await engine(
          syntheticImagesModule: true,
        ).restoreBackup(backup, moduleKeys: {'images'});
        expect(withImages.ok, isTrue);
        expect(
          await File(p.join(directory.path, 'images', 'cover.png')).exists(),
          isTrue,
        );
        expect(
          await File(p.join(directory.path, 'a_data.json')).readAsString(),
          jsonEncode({'items': 1}),
        );
      });
    });

    group('I5 auto-sync interplay', () {
      test(
        'disables autoSync before writing and keeps it off on success',
        () async {
          await writeWebDavConfig();
          await writeData('a_data.json', {'items': 1});
          final backup = (await engine().createBackup())!;

          final result = await engine().restoreBackup(backup);

          expect(result.ok, isTrue);
          expect(readAutoSync(), isFalse);
        },
      );

      test('re-enables autoSync when restore fails before any write', () async {
        await writeWebDavConfig();
        final file = File(p.join(directory.path, 'broken.json'));
        await file.writeAsString('{not json');

        final result = await engine().restoreBackup(file);

        expect(result.ok, isFalse);
        expect(result.wroteAnything, isFalse);
        expect(readAutoSync(), isTrue);
      });

      test('leaves autoSync off when restore fails after a write', () async {
        await writeWebDavConfig();
        // The module write succeeds, then the image phase fails because the
        // `images` path is occupied by a regular file, so creating the
        // images directory throws.
        await File(p.join(directory.path, 'images')).writeAsBytes([0]);
        final file = File(p.join(directory.path, 'restore2.json'));
        await file.writeAsString(
          jsonEncode({
            '_backupFormat': 2,
            'a_data.json': jsonEncode({'items': 1}),
            '_imageRefs': {'images/x.png': '${'0' * 64}.png'},
          }),
        );

        final result = await engine().restoreBackup(file);

        expect(result.ok, isFalse);
        expect(result.wroteAnything, isTrue);
        expect(readAutoSync(), isFalse);
      });

      test('restores normally when no webdav config exists', () async {
        await writeData('a_data.json', {'items': 1});
        final backup = (await engine().createBackup())!;

        final result = await engine().restoreBackup(backup);

        expect(result.ok, isTrue);
        expect(
          await File(p.join(directory.path, 'webdav_config.json')).exists(),
          isFalse,
        );
      });

      test('does not touch config when autoSync is already off', () async {
        await writeWebDavConfig(autoSync: false);
        await writeData('a_data.json', {'items': 1});
        final backup = (await engine().createBackup())!;

        final result = await engine().restoreBackup(backup);

        expect(result.ok, isTrue);
        expect(readAutoSync(), isFalse);
      });

      test('does not toggle incomplete configs', () async {
        await File(p.join(directory.path, 'webdav_config.json')).writeAsString(
          jsonEncode(
            const WebDAVConfig(
              serverUrl: 'https://x.test',
              username: 'u',
              password: '',
              remotePath: '/MyApp',
              autoSync: true,
            ).toJson(),
          ),
        );
        await writeData('a_data.json', {'items': 1});
        final backup = (await engine().createBackup())!;

        final result = await engine().restoreBackup(backup);

        expect(result.ok, isTrue);
        expect(readAutoSync(), isTrue);
      });
    });
  });

  group('runAutoBackupIfNeeded', () {
    test(
      'a failed creation can retry on the same day without restarting',
      () async {
        storage.config['autoBackupEnabled'] = true;
        final instance = engine();
        final file = File(p.join(directory.path, 'a_data.json'));
        await file.writeAsBytes([0xff]);
        await instance.runAutoBackupIfNeeded();
        expect(points(), isEmpty);
        await writeData('a_data.json', {'items': 1});
        await instance.runAutoBackupIfNeeded();
        expect(points(), hasLength(1));
      },
    );

    test('does nothing when disabled', () async {
      await writeData('a_data.json', {'items': 1});
      storage.config['autoBackupEnabled'] = false;

      await engine().runAutoBackupIfNeeded();

      expect(points(), isEmpty);
    });

    test('creates one backup per day', () async {
      await writeData('a_data.json', {'items': 1});
      storage.config['autoBackupEnabled'] = true;
      final instance = engine();

      await instance.runAutoBackupIfNeeded();
      clock.now = clock.now.add(const Duration(seconds: 1));
      await instance.runAutoBackupIfNeeded();

      expect(points(), hasLength(1));
    });

    test('retries when today only has a corrupt bundle', () async {
      await writeData('a_data.json', {'items': 1});
      storage.config['autoBackupEnabled'] = true;
      final corrupt = File(
        p.join(backupDir().path, 'backup_20260724_115959.json'),
      );
      await corrupt.parent.create(recursive: true);
      await corrupt.writeAsString('{not json');

      await engine().runAutoBackupIfNeeded();

      expect(points(), hasLength(1));
      expect(await corrupt.exists(), isTrue);
    });

    test('backs up again on a later day', () async {
      await writeData('a_data.json', {'items': 1});
      storage.config['autoBackupEnabled'] = true;
      final instance = engine();

      await instance.runAutoBackupIfNeeded();
      clock.now = clock.now.add(const Duration(days: 1));
      await writeData('a_data.json', {'items': 2});
      await instance.runAutoBackupIfNeeded();

      expect(points(), hasLength(2));
    });
  });

  group('settings', () {
    test('loadSettings reads shared keys with defaults', () async {
      final instance = engine();
      await instance.loadSettings();
      expect(instance.autoBackupEnabled, isFalse);
      expect(instance.retentionDays, 0);

      storage.config['autoBackupEnabled'] = true;
      storage.config['backupRetentionDays'] = 30;
      await instance.loadSettings();
      expect(instance.autoBackupEnabled, isTrue);
      expect(instance.retentionDays, 30);
    });

    test('saveSettings preserves unrelated config keys', () async {
      storage.config['themeMode'] = 'dark';
      final instance = engine()
        ..autoBackupEnabled = true
        ..retentionDays = 7;

      await instance.saveSettings();

      expect(storage.config['autoBackupEnabled'], isTrue);
      expect(storage.config['backupRetentionDays'], 7);
      expect(storage.config['themeMode'], 'dark');
    });
  });

  test('BackupInfo.displaySize formats B/KB/MB', () {
    BackupInfo info(int size) =>
        BackupInfo(file: File('x'), date: DateTime(2026), sizeBytes: size);

    expect(info(512).displaySize, '512 B');
    expect(info(2048).displaySize, '2.0 KB');
    expect(info(3 * 1024 * 1024).displaySize, '3.0 MB');
  });
}
