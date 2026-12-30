import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:myapps_data/myapps_data.dart';

import 'replica_sync_test.dart' show ReplicaTestServer;

class _AppStore implements StorageAdapter {
  _AppStore(this.dir);
  final Directory dir;
  final preferences = <String, dynamic>{};
  @override
  Future<Directory> getAppDir() async => dir;
  @override
  Future<Map<String, dynamic>> readConfig() async => {...preferences};
  @override
  Future<void> writeConfig(Map<String, dynamic> config) async =>
      preferences.addAll(config);
}

ReplicaMigration _codec() => ReplicaMigration(
  ModuleRegistry([
    for (final name in ['notes', 'tasks'])
      DataModule(
        fileName: '$name.json',
        moduleId: name,
        validate: (text) {
          for (final record in jsonDecode(text)['items'] as List) {
            if (record['name'] is! String) throw const FormatException('name');
          }
        },
        referencedImages: (text) => {
          for (final row in jsonDecode(text)['items'] as List)
            if (row['image'] is String) row['image'] as String,
        },
        merge:
            ({
              required localJson,
              required remoteJson,
              required baseJson,
              required autoResolve,
            }) => throw UnimplementedError(),
      ),
  ]),
  const {
    'notes': {
      'items': ['id'],
    },
    'tasks': {
      'items': ['id'],
    },
  },
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('workspace', () {
    late Directory temp;
    late ReplicaTestServer dav;
    late ReplicaWorkspace a, b;
    const config = WebDAVConfig(
      serverUrl: 'https://dav.test/base/',
      username: 'u',
      password: 'fixture',
      remotePath: '/private/test',
      autoSync: true,
    );
    Future<bool> allowed() async => true;
    Future<ReplicaWorkspace> make(String id) async {
      final store = _AppStore(await Directory('${temp.path}/$id').create());
      final ws = ReplicaWorkspace(
        'fixture',
        _codec(),
        store,
        client: dav.client,
      );
      addTearDown(ws.close);
      return ws;
    }

    File file(ReplicaWorkspace ws, [String name = 'notes']) =>
        File('${(ws.storage as _AppStore).dir.path}/$name.json');
    String doc(String value, {String id = '1', bool image = false}) =>
        jsonEncode({
          'items': [
            {'id': id, 'name': value, if (image) 'image': 'pic.png'},
          ],
        });
    Future<void> start(
      ReplicaWorkspace ws, {
      Set<ReplicaKey> local = const {},
    }) async {
      final id = await ws.inspect(config, authorized: allowed);
      final setup = await ws.prepare(
        config,
        id == null ? ReplicaSource.local : ReplicaSource.registered,
        dataset: id,
        authorized: allowed,
      );
      try {
        await setup.activate(keepLocal: local);
      } finally {
        await setup.dispose();
      }
    }

    Future<void> sync(ReplicaWorkspace ws) async {
      final r = await ws.synchronize(config, authorized: allowed);
      expect(r.success, isTrue, reason: r.error);
    }

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('workspace-test-');
      addTearDown(() => temp.delete(recursive: true));
      dav = ReplicaTestServer();
      addTearDown(dav.client.close);
      a = await make('a');
      b = await make('b');
    });
    test(
      'queued saves never overwrite a concurrent addition and failed groups leave no state',
      () async {
        await start(a);
        await Future.wait([
          for (var i = 0; i < 12; i++)
            a.transaction(() async {
              final text = await a.read(file(a));
              final rows = text == null
                  ? <dynamic>[]
                  : jsonDecode(text)['items'] as List;
              rows.add({'id': '$i', 'name': 'n$i'});
              await a.write(
                file(a),
                jsonEncode({'items': rows}),
                atomicWriteString,
              );
            }),
        ]);
        expect(
          (jsonDecode((await a.read(file(a)))!)['items'] as List).length,
          12,
        );
        final before = a.state.value;
        await expectLater(
          a.transaction(() async {
            await a.write(file(a), doc('uncommitted'), atomicWriteString);
            await a.write(
              file(a, 'tasks'),
              '{"items":[false]}',
              atomicWriteString,
            );
          }),
          throwsA(anything),
        );
        expect(a.state.value, before);
        expect(
          (jsonDecode((await a.read(file(a)))!)['items'] as List).length,
          12,
        );
        expect(await a.read(file(a, 'tasks')), isNull);
      },
    );
    test(
      'scheduler resumes durable edits and coalesces subsequent save signals',
      () async {
        await start(a);
        await a.write(file(a), doc('first'), atomicWriteString);
        await a.close();
        final results = StreamController<AutoSyncResult>.broadcast();
        addTearDown(results.close);
        final scheduler = AutoSyncScheduler(
          localChanges: a.localChanges,
          isAutoSyncActive: () async => true,
          runSync: () async {
            final value = await a.synchronize(config, authorized: allowed);
            results.add(value);
            return value;
          },
          debounceDuration: const Duration(milliseconds: 100),
        );
        addTearDown(scheduler.stop);
        final first = results.stream.first;
        scheduler.start();
        expect(
          (await first.timeout(const Duration(seconds: 10))).success,
          isTrue,
        );
        expect(a.state.value!.pending, 0);
        dav.log.clear();
        final next = results.stream.first;
        await a.write(file(a), doc('second'), atomicWriteString);
        await a.write(file(a), doc('last'), atomicWriteString);
        expect(
          (await next.timeout(const Duration(seconds: 10))).success,
          isTrue,
        );
        expect(
          dav.log.where(
            (e) => e.startsWith('PUT ') && e.endsWith('CURRENT.json'),
          ),
          hasLength(1),
        );
        expect(a.state.value!.pending, 0);
      },
    );
    test(
      'disconnect clears both matching credential files and retains the active data',
      () async {
        final engine = WebDavSyncEngine(
          storage: a.storage,
          workspace: a,
          modules: a.codec.registry,
          defaultRemotePath: '/private/test',
        );
        await engine.saveConfig(config);
        await file(a).writeAsString(doc('saved'));
        await start(a);
        expect((await engine.loadConfig())!.autoSync, isFalse);
        await engine.deleteConfig();
        expect(await engine.loadConfig(), isNull);
        expect(
          File('${file(a).parent.path}/webdav_config.json').existsSync(),
          isFalse,
        );
        await a.close();
        expect(await a.enabled(), isTrue);
        expect(jsonDecode((await a.read(file(a)))!), jsonDecode(doc('saved')));
        await engine.saveConfig(config);
        expect((await engine.loadConfig())!.autoSync, isTrue);
      },
    );
    test('registered joins cannot publish a stale preview', () async {
      await file(a).writeAsString(doc('v1'));
      await start(a);
      final next = await b.prepare(
        config,
        ReplicaSource.registered,
        dataset: a.state.value!.dataset,
        authorized: allowed,
      );
      addTearDown(next.dispose);
      await a.write(file(a), doc('v2'), atomicWriteString);
      await sync(a);
      await expectLater(next.activate(), throwsStateError);
      expect(await b.enabled(), isFalse);
      await start(b);
      expect(jsonDecode((await b.read(file(b)))!), jsonDecode(doc('v2')));
    });
    test(
      'a remote module that fails validation never replaces the live view',
      () async {
        await file(a).writeAsString(doc('checked'));
        await start(a);
        final rogue = await Replica.open(
          Directory('${temp.path}/other'),
          appId: 'fixture',
        );
        addTearDown(rogue.close);
        final session = ReplicaSync(
          rogue,
          config,
          authorized: allowed,
          client: dav.client,
        );
        await session.sync();
        await rogue.commit({
          (module: 'notes', id: '["items","1"]'): {'id': '1', 'name': false},
        });
        await session.sync();
        final before = a.state.value;
        expect(
          (await a.synchronize(config, authorized: allowed)).success,
          isFalse,
        );
        expect(a.state.value, before);
        expect(
          jsonDecode((await a.read(file(a)))!),
          jsonDecode(doc('checked')),
        );
      },
    );
    test(
      'independent additions preserve collection membership on both devices',
      () async {
        await file(a).writeAsString(doc('base'));
        await start(a);
        await start(b);
        for (final device in [a, b]) {
          final payload = jsonDecode((await device.read(file(device)))!) as Map;
          (payload['items'] as List).add({
            'id': device == a ? '2' : '3',
            'name': 'added',
          });
          await device.write(
            file(device),
            jsonEncode(payload),
            atomicWriteString,
          );
        }
        await sync(a);
        await sync(b);
        await sync(a);
        for (final device in [a, b]) {
          final items =
              jsonDecode((await device.read(file(device)))!)['items'] as List;
          expect(items.map((e) => e['id']).toSet(), {'1', '2', '3'});
          expect(device.state.value!.conflicts, 0);
          expect(device.state.value!.pending, 0);
        }
      },
    );
    test(
      'a lost publication receipt survives a restart and new offline edits',
      () async {
        await start(a);
        await a.write(file(a), doc('first'), atomicWriteString);
        dav.loseNextReceipt = true;
        expect(
          (await a.synchronize(config, authorized: allowed)).hasUncertainWrites,
          isTrue,
        );
        await a.close();
        await a.write(file(a), doc('later'), atomicWriteString);
        await sync(a);
        await start(b);
        expect(jsonDecode((await b.read(file(b)))!), jsonDecode(doc('later')));
        expect(a.state.value!.remoteRevision, 3);
      },
    );
    test(
      'legacy cloud data is read only on request and kept in its original directory',
      () async {
        const old = '/base/private/test/notes.json';
        dav.files[old] = utf8.encode(doc('remote'));
        await file(a).writeAsString(doc('local', id: '2'));
        final setup = await a.prepare(
          config,
          ReplicaSource.legacyCloud,
          authorized: allowed,
        );
        addTearDown(setup.dispose);
        expect(setup.review.entries.length, 2);
        expect(dav.log.where((s) => s == 'GET $old'), hasLength(2));
        await setup.activate(
          keepLocal: {(module: 'notes', id: '["items","2"]')},
        );
        expect(utf8.decode(dav.files[old]!), doc('remote'));
        expect(
          (jsonDecode((await a.read(file(a)))!)['items'] as List).length,
          2,
        );
        dav.log.clear();
        await sync(a);
        expect(dav.log.every((line) => line.contains('/v2/')), isTrue);
      },
    );
    test(
      'activate, join, edit, reconnect and review without legacy requests',
      () async {
        await file(a).writeAsString(doc('old'));
        await file(b).writeAsString(doc('separate', id: '2'));
        await start(a);
        await start(b, local: {(module: 'notes', id: '["items","2"]')});
        expect(
          (jsonDecode((await b.read(file(b)))!)['items'] as List).length,
          2,
        );
        expect(await file(b).readAsString(), doc('separate', id: '2'));
        expect(
          dav.log.where(
            (s) => !s.contains('/private/test/v2/') && !s.startsWith('MKCOL '),
          ),
          isEmpty,
        );
        await sync(b);
        await sync(a);
        dav.log.clear();
        await sync(a);
        expect(dav.log, hasLength(1));
        await a.write(file(a), doc('one'), atomicWriteString);
        await b.write(file(b), doc('two'), atomicWriteString);
        await sync(a);
        await sync(b);
        final review = await b.review();
        expect(review.entries, hasLength(1));
        await b.resolveReview(review, {});
        expect(jsonDecode((await b.read(file(b)))!), jsonDecode(doc('one')));
        await b.close();
        expect(await b.enabled(), isTrue);
        expect(jsonDecode((await b.read(file(b)))!), jsonDecode(doc('one')));
        expect(await file(a).readAsString(), doc('old'));
        expect(
          await b.accepts(
            const WebDAVConfig(
              serverUrl: 'https://other.test/',
              username: 'u',
              password: 'fixture',
            ),
          ),
          isFalse,
        );
      },
    );
    test(
      'no consent, failed conditions and changed preview cannot switch stores',
      () async {
        await expectLater(
          a.inspect(config, authorized: () async => false),
          throwsStateError,
        );
        expect(dav.log, isEmpty);
        dav.ignoreConditions = true;
        await expectLater(
          a.inspect(config, authorized: allowed),
          throwsUnsupportedError,
        );
        dav.ignoreConditions = false;
        final draft = await a.prepare(
          config,
          ReplicaSource.local,
          authorized: allowed,
        );
        addTearDown(draft.dispose);
        await file(a).writeAsString(doc('changed'));
        await expectLater(
          draft.activate(),
          throwsA(
            isA<ReplicaSetupException>()
                .having(
                  (e) => e.issue,
                  'reason',
                  ReplicaSetupIssue.localChanged,
                )
                .having((e) => e.module, 'module', 'notes'),
          ),
        );
        expect(await a.enabled(), isFalse);
        expect(dav.files.keys.where((s) => s.endsWith('ROOT.json')), isEmpty);
      },
    );
    test(
      'a busy coordinator keeps the reviewed candidate for another confirmation',
      () async {
        await file(a).writeAsString(doc('pending'));
        await a.inspect(config, authorized: allowed);
        final draft = await a.prepare(
          config,
          ReplicaSource.local,
          authorized: allowed,
        );
        addTearDown(draft.dispose);
        final coordinator = SyncOperationCoordinator.forDirectory(
          file(a).parent,
        );
        final before = dav.log.length;
        final slot = await coordinator.tryRunExclusive(SyncOperationKind.sync, (
          _,
        ) async {
          await expectLater(
            draft.activate(),
            throwsA(
              isA<ReplicaSetupException>().having(
                (e) => e.issue,
                'reason',
                ReplicaSetupIssue.busy,
              ),
            ),
          );
        });
        expect(slot.acquired, isTrue);
        expect(dav.log.length, before);
        final phases = <ReplicaSetupPhase>[];
        await draft.activate(onPhase: phases.add);
        expect(phases, ReplicaSetupPhase.values);
        expect(await a.enabled(), isTrue);
      },
    );
    test(
      'stale local review can refresh without probing twice or publishing stale data',
      () async {
        await a.inspect(config, authorized: allowed);
        final before = dav.log.where((s) => s.contains('probe-')).length;
        final original = await a.prepare(
          config,
          ReplicaSource.local,
          authorized: allowed,
        );
        addTearDown(original.dispose);
        await file(a).writeAsString(doc('new'));
        await expectLater(original.activate(), throwsStateError);
        expect(dav.files, isEmpty);
        await original.dispose();
        final replacement = await a.prepare(
          config,
          ReplicaSource.local,
          authorized: allowed,
        );
        addTearDown(replacement.dispose);
        expect(dav.files, isEmpty);
        await replacement.activate();
        expect(jsonDecode((await a.read(file(a)))!), jsonDecode(doc('new')));
        expect(dav.log.where((s) => s.contains('probe-')).length, before);
      },
    );
    test(
      'legacy work is reported before preview and rechecked before the first upload',
      () async {
        final dir = file(a).parent;
        const store = SyncJournalStore();
        final time = DateTime.utc(2026, 5, 1);
        Future<ReplicaSetup> prepare() =>
            a.prepare(config, ReplicaSource.local, authorized: allowed);
        await store.writePendingConflicts(dir, [
          PersistedPendingConflict(
            moduleId: 'notes',
            fileName: 'notes.json',
            conflictIds: const ['private'],
            localHash: 'a',
            remoteHash: 'b',
            detectedAt: time,
          ),
        ]);
        await expectLater(
          prepare(),
          throwsA(
            isA<ReplicaSetupException>().having(
              (e) => e.issue,
              'reason',
              ReplicaSetupIssue.legacyConflict,
            ),
          ),
        );
        expect(await store.readPendingConflicts(dir), hasLength(1));
        expect(dav.log, isEmpty);
        await store.writePendingConflicts(dir, const []);
        final preview = await prepare();
        addTearDown(preview.dispose);
        await store.writeJournal(
          dir,
          SyncJournalEntry(
            transactionId: 'interrupted',
            operationKind: SyncOperationKind.sync,
            endpointId: 'test',
            configGeneration: 0,
            startedAt: time,
            updatedAt: time,
            modules: {
              'notes.json': SyncModuleCheckpoint(
                moduleId: 'notes',
                fileName: 'notes.json',
                phase: SyncModulePhase.uncertainWrite,
              ),
            },
          ),
        );
        await expectLater(
          preview.activate(),
          throwsA(
            isA<ReplicaSetupException>().having(
              (e) => e.issue,
              'reason',
              ReplicaSetupIssue.legacyUncertain,
            ),
          ),
        );
        expect((await store.readJournal(dir))!.hasUncertainWrites, isTrue);
        expect(dav.files, isEmpty);
        expect(await a.enabled(), isFalse);
      },
    );
    test(
      'a lost root reply returns to discovery and joins the registered library',
      () async {
        await file(a).writeAsString(doc('mine', image: true));
        await Directory('${file(a).parent.path}/images').create();
        await File(
          '${file(a).parent.path}/images/pic.png',
        ).writeAsBytes([1, 3, 5]);
        await a.inspect(config, authorized: allowed);
        final preview = await a.prepare(
          config,
          ReplicaSource.local,
          authorized: allowed,
        );
        addTearDown(preview.dispose);
        dav.loseRootReceipt = true;
        await expectLater(preview.activate(), throwsA(isA<TimeoutException>()));
        expect(preview.phase, ReplicaSetupPhase.publishing);
        await preview.dispose();
        expect(await a.enabled(), isFalse);
        final root = dav.files.keys.singleWhere((k) => k.endsWith('ROOT.json'));
        final registered = dav.files[root];
        await start(a);
        expect(dav.files[root], registered);
        expect(
          dav.log.where((s) => s.startsWith('PUT ') && s.endsWith('ROOT.json')),
          hasLength(1),
        );
        expect(
          jsonDecode((await a.read(file(a)))!),
          jsonDecode(doc('mine', image: true)),
        );
        expect(
          await File('${(await a.assets()).path}/images/pic.png').readAsBytes(),
          [1, 3, 5],
        );
      },
    );
    test(
      'two simultaneous initializers never promote different datasets',
      () async {
        await file(a).writeAsString(doc('a'));
        await file(b).writeAsString(doc('b'));
        final first = await a.prepare(
          config,
          ReplicaSource.local,
          authorized: allowed,
        );
        addTearDown(first.dispose);
        final second = await b.prepare(
          config,
          ReplicaSource.local,
          authorized: allowed,
        );
        addTearDown(second.dispose);
        await first.activate();
        await expectLater(second.activate(), throwsStateError);
        expect(await b.enabled(), isFalse);
        await start(b);
        expect(jsonDecode((await b.read(file(b)))!), jsonDecode(doc('a')));
        expect(await file(b).readAsString(), doc('b'));
      },
    );
    test(
      'multi-module transactions, images, backup, ZIP and restore approval',
      () async {
        await start(a);
        final dir = await a.assets();
        await File('${dir.path}/images/pic.png').writeAsBytes([1, 2, 3]);
        await a.transaction(() async {
          await a.write(
            file(a),
            doc('picture', image: true),
            atomicWriteString,
          );
          await a.write(file(a, 'tasks'), doc('other'), atomicWriteString);
        });
        expect(a.state.value!.revision, 1);
        await sync(a);
        await start(b);
        expect(
          await File('${(await b.assets()).path}/images/pic.png').readAsBytes(),
          [1, 2, 3],
        );
        final backups = BackupEngine(
          storage: a.storage,
          modules: a.codec.registry,
          workspace: a,
          timeline: ModuleTimeline(a.appId, a.codec),
          defaultRemotePath: '/fixture',
        );
        final initial = (await backups.createBackup())!;
        await a.write(file(a, 'tasks'), doc('changed'), atomicWriteString);
        final original = (await backups.createBackup())!;
        expect(
          jsonDecode(await original.readAsString())['chain'],
          hasLength(2),
        );
        await backups.deleteBackup(initial);
        final point = (await backups.listBackups()).single.file;
        expect(jsonDecode(await point.readAsString())['chain'], hasLength(1));
        await a.close();
        expect((await backups.createBackup())!.path, point.path);
        final zip = ZipTransfer(
          storage: a.storage,
          modules: a.codec.registry,
          workspace: a,
          archiveNamePrefix: 'example_',
        );
        final exported = (await zip.exportZip(temp.path))!;
        await a.write(file(a), doc('modified'), atomicWriteString);
        expect((await backups.restoreBackup(point)).ok, isTrue);
        expect(a.state.value!.paused, isTrue);
        expect(
          (await a.synchronize(config, authorized: allowed)).success,
          isFalse,
        );
        await a.approveRestore(a.state.value!.revision);
        expect((await backups.restoreBackup(original)).ok, isTrue);
        expect(await zip.importZip(exported), isTrue);
        expect(
          jsonDecode((await a.read(file(a)))!),
          jsonDecode(doc('picture', image: true)),
        );
        expect(await file(a).exists(), isFalse);
      },
    );
  });
}
