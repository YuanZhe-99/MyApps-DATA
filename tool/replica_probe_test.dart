// Run only against a disposable loopback WebDAV server with an empty root.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:myapps_data/myapps_data.dart';
import 'package:uuid/uuid.dart';

void main() {
  test(
    'verify exclusive creation and replacement on disposable loopback DAV',
    () async {
      final port = int.parse(Platform.environment['REPLICA_DAV_PORT']!);
      final root = await Directory.systemTemp.createTemp('replica-probe-');
      addTearDown(() => root.delete(recursive: true));
      final replica = await Replica.open(root, appId: 'sample');
      addTearDown(replica.close);
      final config = WebDAVConfig(
        serverUrl: 'http://127.0.0.1:$port',
        remotePath: '/test-${const Uuid().v4()}',
        username: 'test',
        password: 'fixture',
      );
      final sync = ReplicaSync(replica, config, authorized: () async => true);
      await sync.probe();
      expect((await replica.status()).dataset, isNull);
    },
  );
}
