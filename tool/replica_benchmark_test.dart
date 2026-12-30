// Run with flutter test --no-pub --reporter expanded tool/replica_benchmark_test.dart.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:myapps_data/myapps_data.dart';

void main() {
  test(
    '10k records, individual durable edits and one incremental archive',
    () async {
      final root = await Directory.systemTemp.createTemp('replica-benchmark-');
      addTearDown(() => root.delete(recursive: true));
      final db = await Replica.open(
        Directory('${root.path}/live'),
        appId: 'bench',
      );
      addTearDown(db.close);
      final timeline = ReplicaTimeline(db, Directory('${root.path}/backup'));
      const count = 10000;
      const edits = 100;
      final initial = <ReplicaKey, ReplicaValue>{
        for (var i = 0; i < count; i++)
          (module: 'sample', id: '$i'): {'id': i, 'value': 'a' * 480},
      };
      final load = Stopwatch()..start();
      await db.commit(initial);
      load.stop();
      await timeline.archive();
      final packs = Directory('${root.path}/backup/packs');
      final first = packs.listSync().whereType<File>().single;
      final samples = <int>[];
      for (var i = 0; i < edits; i++) {
        final timer = Stopwatch()..start();
        await db.commit({
          (module: 'sample', id: '$i'): {'id': i, 'value': 'b' * 480},
        });
        samples.add(timer.elapsedMicroseconds);
      }
      samples.sort();
      final delta = (await timeline.archive())!;
      expect(delta.changedRecords, edits);
      expect((await timeline.preview(delta.id)).rows, hasLength(count));
      final next = packs.listSync().whereType<File>().singleWhere(
        (f) => f.path != first.path,
      );
      stdout.writeln(
        'initial=${load.elapsedMilliseconds}ms edits=$edits median=${samples[49]}us p95=${samples[94]}us checkpoint=${first.lengthSync()}B delta=${next.lengthSync()}B',
      );
    },
  );
}
