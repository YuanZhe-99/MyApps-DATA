import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:myapps_data/myapps_data.dart';

void main() {
  const first = (module: 'notes', id: '1');
  const second = (module: 'tasks', id: '1');
  late Directory root;
  late Replica store;

  test(
    'legacy engine and scheduler updates preserve newer dirty generations and remote progress',
    () async {
      const engine = SyncJournalStore();
      const scheduler = SyncJournalStore(maxDiagnosticEntries: 12);
      await Future.wait([
        scheduler.updateState(root, (s) => s.copyWith(dirtyGeneration: 4)),
        engine.writeState(
          root,
          const PersistedSyncState(
            dirtyGeneration: 2,
            completedGeneration: 2,
            syncedModules: {'notes'},
            pendingImageUploads: ['test.jpg'],
          ),
        ),
        scheduler.updateState(
          root,
          (s) => s.copyWith(hasUncertainWrites: true),
        ),
      ]);
      final state = await engine.readState(root);
      expect(state.dirtyGeneration, 4);
      expect(state.completedGeneration, 2);
      expect(state.syncedModules, {'notes'});
      expect(state.pendingImageUploads, ['test.jpg']);
      expect(state.hasUncertainWrites, isTrue);
    },
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('replica-test-');
    addTearDown(() => root.delete(recursive: true));
    store = await Replica.open(root, appId: 'test');
    addTearDown(() => store.close());
  });

  test(
    'multi-module writes, no-op detection and restart retain pending work',
    () async {
      expect(
        await store.commit({
          first: {'a': 1, 'z': 2},
          second: {'n': '中文'},
        }),
        1,
      );
      expect(
        await store.commit({
          first: {'z': 2, 'a': 1},
        }),
        1,
      );
      await expectLater(
        store.commit({first: null}, expectedRevision: 0),
        throwsStateError,
      );
      await store.close();
      await expectLater(Replica.open(root, appId: 'foreign'), throwsStateError);
      store = await Replica.open(root, appId: 'test');
      expect((await store.status()).pending, 2);
      expect((await store.snapshot()).rows[second], {'n': '中文'});
      expect(await store.commit({first: null}), 2);
      expect((await store.status()).pending, 1);
    },
  );

  test('a missing resource rolls back every change in a transaction', () async {
    final key = Replica.imageKey('cover.png');
    await expectLater(
      store.commit({
        first: {'a': 1},
        key: {'sha256': '0' * 64, 'bytes': 1},
      }),
      throwsFormatException,
    );
    expect((await store.status()).revision, 0);
    expect(await store.read(first), isNull);
    final bytes = Uint8List.fromList([1, 2, 3]);
    await store.commit({key: await store.stageImage(bytes)});
    expect(await store.readImage('cover.png'), bytes);
  });

  test(
    'independent incremental archive recovers records and images to a fresh database',
    () async {
      final backup = await Directory.systemTemp.createTemp('replica-archive-');
      addTearDown(() => backup.delete(recursive: true));
      final timeline = ReplicaTimeline(store, backup);
      final key = Replica.imageKey('p.png');
      await store.commit({
        first: {'v': 1},
        second: {'n': 'unchanged'},
        key: await store.stageImage(Uint8List.fromList([1, 2])),
      });
      final initial = (await timeline.archive())!;
      expect(await timeline.archive(), isNull);
      await store.commit({first: null});
      final delta = (await timeline.archive())!;
      expect(delta.changedRecords, 1);
      expect(delta.segments, 2);
      expect((await timeline.preview(initial.id)).rows[first], {'v': 1});
      expect((await timeline.list()).length, 2);
      await store.close();
      await root.delete(recursive: true);
      store = await Replica.open(root, appId: 'test');
      final recovery = ReplicaTimeline(store, backup);
      var paused = false;
      final rev = await recovery.restore(
        delta.id,
        expectedRevision: 0,
        disableAutoSync: () async {
          paused = true;
        },
      );
      expect(paused, isTrue);
      expect((await store.status()).paused, isTrue);
      expect(await store.read(first), isNull);
      expect(await store.read(second), {'n': 'unchanged'});
      expect(await store.readImage('p.png'), [1, 2]);
      await recovery.approveRestore(rev);
      expect((await store.status()).paused, isFalse);
      await recovery.restore(
        initial.id,
        expectedRevision: rev,
        disableAutoSync: () async {},
        keys: {first},
      );
      expect(await store.read(first), {'v': 1});
      expect(await store.read(second), {'n': 'unchanged'});
    },
  );

  test('corrupt archive cannot replace live data or trigger a pause', () async {
    final backup = await Directory.systemTemp.createTemp('replica-archive-');
    addTearDown(() => backup.delete(recursive: true));
    final timeline = ReplicaTimeline(store, backup);
    await store.commit({
      first: {'v': 1},
    });
    final point = (await timeline.archive())!;
    final rev = await store.commit({
      first: {'v': 2},
    });
    final file = Directory(
      '${backup.path}/packs',
    ).listSync().whereType<File>().single;
    await file.writeAsBytes([0]);
    await expectLater(
      timeline.restore(
        point.id,
        expectedRevision: rev,
        disableAutoSync: () async {
          fail('pause');
        },
      ),
      throwsFormatException,
    );
    expect(await store.read(first), {'v': 2});
  });
}
