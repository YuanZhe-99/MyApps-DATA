import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:myapps_data/myapps_data.dart';

void main() {
  const original = {
    'extension': {'future': true},
    'list': [
      {
        'a': 'a:b',
        'b': 'c',
        'value': 1,
        'extra': {'nested': 42},
      },
      {'a': 'a', 'b': 'b:c', 'value': 2},
    ],
    'dict': {
      'key': {'another': 1},
    },
  };
  final migration = ReplicaMigration(
    ModuleRegistry([
      DataModule(
        fileName: 'data.json',
        moduleId: 'data',
        validate: (text) {
          jsonDecode(text) as Map;
        },
        referencedImages: (_) => {'a.svg'},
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
      'data': {
        'list': ['a', 'b'],
        'dict': [],
      },
    },
  );
  late Directory source;
  late Replica db;
  setUp(() async {
    final temp = await Directory.systemTemp.createTemp('replica-import-');
    addTearDown(() => temp.delete(recursive: true));
    source = await Directory('${temp.path}/old').create();
    db = await Replica.open(Directory('${temp.path}/new'), appId: 'example');
    addTearDown(db.close);
  });

  test(
    'only registered records and references cross the one-time boundary',
    () async {
      await File(
        '${source.path}/data.json',
      ).writeAsString(jsonEncode(original));
      await File('${source.path}/private.json').writeAsString('{}');
      await Directory('${source.path}/images').create();
      await File('${source.path}/images/a.svg').writeAsBytes([1, 2]);
      await File('${source.path}/images/unrelated.svg').writeAsBytes([3, 4]);
      expect(await migration.fromDirectory(db, source), 1);
      final rows = (await db.snapshot()).rows;
      expect(rows, hasLength(5));
      expect(jsonDecode(migration.document('data', rows)!), original);
      expect(await db.readImage('unrelated.svg'), isNull);
      await expectLater(migration.fromDirectory(db, source), throwsStateError);
      expect(
        await File('${source.path}/data.json').readAsString(),
        jsonEncode(original),
      );
    },
  );

  test(
    'reject duplicate tuples and a source that changes during review',
    () async {
      expect(
        () => migration.split(
          'data',
          '{"list":[{"a":"1","b":"1"},{"a":"1","b":"1"}]}',
        ),
        throwsFormatException,
      );
      var read = 0;
      await expectLater(
        migration.importInto(
          db,
          readModule: (_) async =>
              jsonEncode({...original, 'revision': ++read}),
          readImage: (_) async => utf8.encode('image'),
        ),
        throwsStateError,
      );
      expect((await db.status()).revision, 0);
    },
  );

  test(
    'only declared lists can preserve repeated grouping keys in the header',
    () {
      final codec = ReplicaMigration(
        migration.registry,
        migration.layout,
        inlineOnDuplicate: const {('data', 'list')},
      );
      final unique = jsonEncode(original);
      expect(codec.split('data', unique), migration.split('data', unique));
      final repeated = {
        ...original,
        'list': [
          ...original['list'] as List,
          {'a': 'a:b', 'b': 'c', 'value': 3},
          {'a': 'a:b', 'b': 'c', 'value': 3},
        ],
      };
      final rows = codec.split('data', jsonEncode(repeated));
      expect(rows, hasLength(2));
      expect(jsonDecode(codec.document('data', rows)!), repeated);
      expect(jsonDecode(migration.document('data', rows)!), repeated);
      expect(
        () => codec.split(
          'data',
          jsonEncode({
            'list': [
              ...repeated['list'] as List,
              {'a': 'bad'},
            ],
          }),
        ),
        throwsFormatException,
      );
      expect(
        () => ReplicaMigration(
          migration.registry,
          migration.layout,
          inlineOnDuplicate: const {('data', 'dict')},
        ),
        throwsArgumentError,
      );
    },
  );

  test(
    'legacy cloud import requires consent and only reads old allowlisted paths',
    () async {
      const config = WebDAVConfig(
        serverUrl: 'https://dav.test/files',
        username: 'u',
        password: 'fixture',
        remotePath: '/Example',
      );
      final calls = <String>[];
      var locked = true;
      final client = MockClient((r) async {
        expect(r.method, 'GET');
        calls.add(r.url.path);
        return switch (r.url.path) {
          '/files/Example/.lock' => http.Response('', locked ? 200 : 404),
          '/files/Example/data.json' => http.Response(
            jsonEncode(original),
            200,
          ),
          '/files/Example/images/a.svg' => http.Response.bytes([3, 4], 200),
          _ => throw StateError('Unexpected old path'),
        };
      });
      addTearDown(client.close);
      Future<int> load(bool consent) => migration.fromLegacyCloud(
        db,
        config,
        authorized: () async => consent,
        client: client,
      );
      await expectLater(load(false), throwsStateError);
      expect(calls, isEmpty);
      await expectLater(load(true), throwsStateError);
      expect((await db.status()).revision, 0);
      locked = false;
      expect(await load(true), 1);
      expect(await db.readImage('a.svg'), [3, 4]);
      expect(calls.last, '/files/Example/.lock');
    },
  );

  for (final format in [1, 2]) {
    test('reads v$format legacy backups without copying preferences', () async {
      final file = File('${source.path}/backup.json');
      final bytes = [1, 2, 3];
      final name = '${sha256BytesHex(bytes)}.svg';
      if (format == 2) {
        await Directory('${source.path}/blobs').create();
        await File('${source.path}/blobs/$name').writeAsBytes(bytes);
      }
      await file.writeAsString(
        jsonEncode({
          '_backupFormat': format,
          'data.json': jsonEncode(original),
          'private.json': '{}',
          if (format == 2)
            '_imageRefs': {'images/a.svg': name}
          else
            '_images': {'a.svg': base64Encode(bytes)},
        }),
      );
      await migration.fromBackup(db, file);
      expect(await db.readImage('a.svg'), bytes);
      expect(
        jsonDecode(migration.document('data', (await db.snapshot()).rows)!),
        original,
      );
    });
  }
}
