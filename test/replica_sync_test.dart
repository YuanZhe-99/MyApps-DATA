import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:myapps_data/myapps_data.dart';

class ReplicaTestServer {
  final files = <String, Uint8List>{};
  final log = <String>[];
  bool weak = false;
  bool ignoreConditions = false;
  bool loseNextReceipt = false;
  bool loseRootReceipt = false;
  bool breakUpload = false;
  Future<void> Function()? beforePublish;
  late final client = MockClient(handle);

  Future<http.Response> handle(http.Request request) async {
    final path = request.url.path;
    final method = request.method;
    log.add('$method $path');
    expect(request.followRedirects, isFalse);
    if (method == 'MKCOL') return http.Response('', 201);
    if (path.endsWith('CURRENT.json') &&
        method == 'PUT' &&
        beforePublish != null) {
      final action = beforePublish!;
      beforePublish = null;
      await action();
    }
    final value = files[path];
    String tag(Uint8List data) =>
        '${weak ? 'W/' : ''}"${sha256BytesHex(data)}"';
    if (method == 'GET') {
      if (value == null) return http.Response('', 404);
      if (request.headers['if-none-match'] == tag(value)) {
        return http.Response('', 304);
      }
      return http.Response.bytes(value, 200, headers: {'etag': tag(value)});
    }
    if (method == 'DELETE') {
      files.remove(path);
      return http.Response('', 204);
    }
    expect(method, 'PUT');
    final match = request.headers['if-match'];
    if (match == null) expect(request.headers['if-none-match'], '*');
    if (!ignoreConditions &&
        (match == null
            ? value != null
            : value == null || tag(value) != match)) {
      return http.Response('', 412);
    }
    if (breakUpload && path.contains('/packs/')) {
      files[path] = Uint8List.fromList([0x1f, 0x8b]);
      throw TimeoutException('offline');
    }
    files[path] = request.bodyBytes;
    if ((loseNextReceipt && path.endsWith('CURRENT.json')) ||
        (loseRootReceipt && path.endsWith('ROOT.json'))) {
      loseNextReceipt = loseRootReceipt = false;
      throw TimeoutException('lost reply');
    }
    return http.Response(
      '',
      value == null ? 201 : 204,
      headers: {'etag': tag(request.bodyBytes)},
    );
  }
}

void main() {
  const key = (module: 'records', id: '1');
  const other = (module: 'records', id: '2');
  late ReplicaTestServer server;
  late Directory temp;
  late Replica a, b;
  late ReplicaSync first, second;
  ReplicaSync connect(
    Replica db, {
    String path = '/App',
    bool allow = true,
    http.Client? client,
  }) => ReplicaSync(
    db,
    WebDAVConfig(
      serverUrl: 'https://dav.test/dav/base/',
      username: 'u',
      password: 'fixture',
      remotePath: path,
    ),
    client: client ?? server.client,
    authorized: () async => allow,
  );
  Future<Replica> open(String name, {String app = 'app'}) async {
    final db = await Replica.open(Directory('${temp.path}/$name'), appId: app);
    addTearDown(db.close);
    return db;
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('replica-dav-');
    addTearDown(() => temp.delete(recursive: true));
    server = ReplicaTestServer();
    addTearDown(server.client.close);
    a = await open('a');
    b = await open('b');
    first = connect(a);
    second = connect(b);
  });

  test(
    'loopback HTTP preserves validators, binary packs and explicit empty root',
    () async {
      final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => httpServer.close(force: true));
      httpServer.listen((request) async {
        final body = await request.fold(
          BytesBuilder(),
          (b, chunk) => b..add(chunk),
        );
        final forwarded = http.Request(request.method, request.requestedUri)
          ..followRedirects = false
          ..bodyBytes = body.takeBytes();
        request.headers.forEach(
          (key, values) => forwarded.headers[key] = values.join(','),
        );
        final result = await server.handle(forwarded);
        request.response.statusCode = result.statusCode;
        result.headers.forEach(request.response.headers.set);
        if (result.bodyBytes.isNotEmpty) request.response.add(result.bodyBytes);
        await request.response.close();
      });
      final config = WebDAVConfig(
        serverUrl: 'http://127.0.0.1:${httpServer.port}/account',
        username: 'u',
        password: 'test',
      );
      final left = ReplicaSync(a, config, authorized: () async => true);
      final right = ReplicaSync(b, config, authorized: () async => true);
      await left.sync(initialize: true);
      await a.commit({
        key: {'text': '同步'},
      });
      await left.sync();
      await right.sync();
      expect(await b.read(key), {'text': '同步'});
      expect(
        server.files.keys.every((name) => name.startsWith('/account/v2/')),
        isTrue,
      );
      server.log.clear();
      await right.sync();
      expect(server.log, hasLength(1));
    },
  );

  test(
    'privacy, explicit setup, custom root, legacy isolation and strong validators',
    () async {
      await expectLater(
        connect(a, allow: false).sync(initialize: true),
        throwsStateError,
      );
      expect(server.log, isEmpty);
      await expectLater(first.sync(), throwsStateError);
      expect(server.files, isEmpty);
      server.weak = true;
      await expectLater(first.sync(initialize: true), throwsUnsupportedError);
      server.weak = false;
      server.ignoreConditions = true;
      await expectLater(first.sync(initialize: true), throwsUnsupportedError);
      expect(server.files, isEmpty);
      server.ignoreConditions = false;
      final custom = connect(a, path: '/custom name/日常/');
      await custom.sync(initialize: true);
      final path = Uri.parse(
        'https://dav.test/dav/base/custom%20name/日常/v2/ROOT.json',
      ).path;
      expect(server.files.containsKey(path), isTrue);
      expect(
        server.log.any((r) => r.contains('.lock') || r.contains('images/')),
        isFalse,
      );
      await expectLater(first.sync(), throwsStateError);
      final foreign = connect(
        await open('foreign', app: 'another'),
        path: '/custom name/日常/',
      );
      await expectLater(foreign.sync(), throwsFormatException);
    },
  );

  for (final locks in [
    {1},
    {2},
    {1, 2},
  ]) {
    test(
      'Nextcloud locks $locks still require two independent 412 responses',
      () async {
        final counts = {false: 0, true: 0};
        final rejected = <bool>[];
        final client = MockClient((r) async {
          if (r.method != 'PUT') return server.handle(r);
          final replace = r.headers.containsKey('if-match');
          if (!replace) expect(r.headers['if-none-match'], '*');
          final index = counts.update(replace, (v) => v + 1);
          if (locks.contains(index)) return http.Response('locked', 423);
          final result = await server.handle(r);
          if (result.statusCode == 412) rejected.add(replace);
          return result;
        });
        addTearDown(client.close);
        await connect(a, client: client).probe();
        expect(rejected, [false, true]);
        expect(counts.values, everyElement(locks.length == 2 ? 4 : 3));
        expect(server.files, isEmpty);
        expect((await a.status()).dataset, isNull);
      },
    );
  }

  test(
    'Nextcloud separates probe and manifest updates from the observed second',
    () async {
      final observed = <String, Stopwatch>{};
      final manifests = <int>[];
      var replacements = 0;
      final client = MockClient((r) async {
        final path = r.url.path;
        if (r.method == 'PUT' && r.headers.containsKey('if-match')) {
          expect(
            observed[path]!.elapsed,
            greaterThanOrEqualTo(const Duration(seconds: 1)),
          );
          replacements++;
        }
        final response = await server.handle(r);
        if (r.method == 'GET') {
          observed[path] = Stopwatch()..start();
          if (path.endsWith('CURRENT.json')) manifests.add(response.statusCode);
        }
        return response;
      });
      addTearDown(client.close);
      final sync = ReplicaSync(
        a,
        const WebDAVConfig(
          serverUrl: 'https://dav.test/cloud/remote.php/dav/files/u',
          username: 'u',
          password: 'fixture',
          remotePath: '/App',
        ),
        client: client,
        authorized: () async => true,
      );
      await sync.sync(initialize: true);
      expect(replacements, 3);
      await a.commit({
        key: {'v': 1},
      });
      server.log.clear();
      expect((await sync.sync()).pending, 0);
      expect(manifests.last, 304);
      expect(replacements, 4);
      expect(server.log, hasLength(4));
      server.log.clear();
      await sync.sync();
      expect(server.log, hasLength(1));
    },
  );

  test(
    'a competing create may return 404 only with a verified winner',
    () async {
      for (final winners in [0, 1]) {
        var creates = 0;
        final client = MockClient((r) async {
          if (r.method == 'PUT' &&
              r.headers['if-none-match'] == '*' &&
              ++creates <= 2 - winners) {
            return http.Response('', 404);
          }
          return server.handle(r);
        });
        addTearDown(client.close);
        final result = connect(a, client: client).probe();
        if (winners == 0) {
          await expectLater(
            result,
            throwsA(
              isA<ReplicaHttpException>().having(
                (e) => e.status,
                'status',
                404,
              ),
            ),
          );
          expect(creates, 2);
          expect(server.log.where((s) => s.startsWith('DELETE')), isEmpty);
        } else {
          await result;
          expect(creates, 3);
        }
        expect(server.files, isEmpty);
      }
    },
  );

  test('a lock cannot hide ignored duplicate or stale conditions', () async {
    for (final failReplacement in [false, true]) {
      var writes = 0;
      final client = MockClient((r) async {
        if (r.method == 'PUT' &&
            r.headers.containsKey('if-match') == failReplacement) {
          if (++writes == 2) return http.Response('', 423);
          if (writes == 3) return http.Response('', 204);
        }
        return server.handle(r);
      });
      addTearDown(client.close);
      await expectLater(
        connect(a, client: client).sync(initialize: true),
        throwsUnsupportedError,
      );
      expect(writes, 3);
      expect(server.files, isEmpty);
    }
  });

  test(
    'persistent lock is bounded and a fresh setup can retry safely',
    () async {
      var writes = 0;
      final client = MockClient((r) async {
        if (r.method == 'PUT') {
          writes++;
          return http.Response('private body', 423);
        }
        return server.handle(r);
      });
      addTearDown(client.close);
      await expectLater(
        connect(a, client: client).sync(initialize: true),
        throwsA(
          isA<ReplicaHttpException>()
              .having((e) => e.status, 'status', 423)
              .having((e) => e.method, 'method', 'PUT')
              .having((e) => e.toString(), 'safe message', 'WebDAV HTTP 423'),
        ),
      );
      expect(writes, 3);
      expect(server.log.where((s) => s.startsWith('DELETE')), isEmpty);
      expect((await a.status()).dataset, isNull);
      await first.sync(initialize: true);
      expect((await a.status()).dataset, isNotNull);
    },
  );

  test(
    'failed peer still cleans up a confirmed probe and preserves the registered library',
    () async {
      await first.sync(initialize: true);
      final original = {...server.files};
      var writes = 0;
      final client = MockClient((r) async {
        if (r.method == 'PUT' && ++writes == 1) return http.Response('', 503);
        return server.handle(r);
      });
      addTearDown(client.close);
      await expectLater(
        connect(b, client: client).sync(),
        throwsA(
          isA<ReplicaHttpException>().having((e) => e.status, 'status', 503),
        ),
      );
      expect(server.log.last, startsWith('DELETE /dav/base/App/v2/probe-'));
      expect(server.files, original);
      expect((await b.status()).dataset, isNull);
      await second.sync();
      expect((await b.status()).dataset, (await a.status()).dataset);
    },
  );

  test('only 409 creates missing parents inside the configured path', () async {
    final folders = <String>[];
    final client = MockClient((r) async {
      if (r.method != 'MKCOL') return server.handle(r);
      expect(r.followRedirects, isFalse);
      folders.add(Uri.decodeFull(r.url.path));
      return http.Response('', switch (folders.length) {
        1 => 409,
        2 => 405,
        _ => 201,
      });
    });
    addTearDown(client.close);
    await connect(a, client: client, path: '/custom name/日常/App/').probe();
    expect(folders, [
      '/dav/base/custom name/日常/App/',
      '/dav/base/custom name/',
      '/dav/base/custom name/日常/',
      '/dav/base/custom name/日常/App/',
      '/dav/base/custom name/日常/App/v2/',
    ]);
    expect(server.files, isEmpty);
    for (final code in [301, 401, 403, 404, 409, 423, 429, 507]) {
      var count = 0;
      final bad = MockClient((r) async {
        expect(r.followRedirects, isFalse);
        count++;
        return http.Response('private body', code);
      });
      addTearDown(bad.close);
      await expectLater(
        connect(
          a,
          client: bad,
          path: code == 409 ? '/App' : '/one/two',
        ).probe(),
        throwsA(
          isA<ReplicaHttpException>().having((e) => e.status, 'status', code),
        ),
      );
      expect(count, 1);
    }
  });

  test('single request when idle, 4 for an edit and 2 for its pull', () async {
    await a.commit({
      key: {'v': 'initial', 'future': 1},
    });
    await first.sync(initialize: true);
    await second.sync();
    expect(await b.read(key), await a.read(key));
    server.log.clear();
    await second.sync();
    expect(server.log, hasLength(1));
    await b.commit({
      other: {'v': 2},
    });
    server.log.clear();
    expect((await second.sync()).pending, 0);
    expect(server.log, hasLength(4));
    server.log.clear();
    await first.sync();
    expect(server.log, hasLength(2));
    expect(await a.read(other), {'v': 2});
  });

  test(
    'bulk removal keeps the receiving device intact until explicit review',
    () async {
      final data = {
        for (var i = 0; i < 25; i++) (module: 'rows', id: '$i'): {'n': i},
      };
      await a.commit(data);
      await first.sync(initialize: true);
      await second.sync();
      await a.commit({for (final key in data.keys.take(20)) key: null});
      await first.sync();
      expect((await second.sync()).conflicts, 20);
      expect((await b.snapshot()).rows, hasLength(25));
      final review = await b.conflicts();
      await b.resolve({
        for (final key in review.entries.keys) key: null,
      }, expectedRevision: review.revision);
      expect((await b.snapshot()).rows, hasLength(5));
      expect((await second.sync()).pending, 0);
    },
  );

  test(
    'reopening a binding detects a missing registration and never seeds again',
    () async {
      await first.sync(initialize: true);
      server.files.remove('/dav/base/App/v2/ROOT.json');
      await a.close();
      a = await open('a');
      await a.commit({
        key: {'v': 5},
      });
      server.log.clear();
      await expectLater(
        connect(a).sync(initialize: true),
        throwsA(isA<ReplicaHttpException>()),
      );
      expect(server.log, ['GET /dav/base/App/v2/ROOT.json']);
      expect((await a.status()).pending, 1);
    },
  );

  test('lost root reply, attachment recovery and late device review', () async {
    final pixels = Uint8List.fromList([1, 2, 3]);
    await a.commit({
      key: {'v': 1},
      Replica.imageKey('photo'): await a.stageImage(pixels),
    });
    server.loseRootReceipt = true;
    await expectLater(
      first.sync(initialize: true),
      throwsA(isA<TimeoutException>()),
    );
    expect((await first.sync()).pending, 0);
    await b.commit({
      other: {'v': 'offline'},
    });
    expect((await second.sync()).conflicts, 1);
    expect(await b.readImage('photo'), pixels);
    final review = await b.conflicts();
    expect(review.entries[other]!.remote, isNull);
    await b.resolve({
      other: review.entries[other]!.local,
    }, expectedRevision: review.revision);
    await second.sync();
    await first.sync();
    expect(await a.read(other), {'v': 'offline'});
  });

  test(
    'lost publication receipt survives restart, later edit and another device publishing',
    () async {
      await first.sync(initialize: true);
      await second.sync();
      await a.commit({
        key: {'v': 1},
      });
      server.beforePublish = () async {
        await a.commit({
          key: {'v': 2},
        });
      };
      server.loseNextReceipt = true;
      await expectLater(first.sync(), throwsA(isA<TimeoutException>()));
      expect((await a.status()).publishing, isTrue);
      await a.close();
      await b.commit({
        other: {'v': 3},
      });
      await second.sync();
      expect(await b.read(key), {'v': 1});
      a = await open('a');
      final recovered = await connect(a).sync();
      expect(recovered.remoteRevision, 4);
      expect(recovered.conflicts, 0);
      expect(recovered.pending, 0);
      await second.sync();
      expect(await b.read(key), {'v': 2});
      expect(await a.read(other), {'v': 3});
    },
  );

  test(
    'simultaneous initialization picks one app root and preserves losing data',
    () async {
      await a.commit({
        key: {'v': 'left'},
      });
      await b.commit({
        key: {'v': 'right'},
      });
      final states = await Future.wait([
        first.sync(initialize: true),
        second.sync(initialize: true),
      ]);
      expect(states.map((s) => s.dataset).toSet(), hasLength(1));
      expect(states.map((s) => s.conflicts).toList()..sort(), [0, 1]);
      expect(await a.read(key), {'v': 'left'});
      expect(await b.read(key), {'v': 'right'});
      expect(
        server.files.keys.where((p) => p.endsWith('ROOT.json')),
        hasLength(1),
      );
    },
  );

  test(
    'conditional race rebases nonoverlapping edits and exposes delete/modify conflicts',
    () async {
      await first.sync(initialize: true);
      await second.sync();
      await a.commit({
        key: {'v': 1},
      });
      await b.commit({
        other: {'v': 2},
      });
      server.beforePublish = () async {
        await second.sync();
      };
      final merged = await first.sync();
      expect(merged.remoteRevision, 3);
      await second.sync();
      expect((await a.snapshot()).rows, (await b.snapshot()).rows);
      await a.commit({key: null});
      await b.commit({
        key: {'v': 3},
      });
      await first.sync();
      expect((await second.sync()).conflicts, 1);
      final review = await b.conflicts();
      expect(review.entries[key]!.ancestor, {'v': 1});
      expect(review.entries[key]!.remote, isNull);
      await b.commit({
        other: {'v': 4},
      });
      await expectLater(
        b.resolve({key: null}, expectedRevision: review.revision),
        throwsStateError,
      );
    },
  );

  test(
    'failed upload remains invisible, checkpoint catches up, missing head cannot reseed',
    () async {
      await first.sync(initialize: true);
      await second.sync();
      await a.commit({
        key: {'v': 1},
      });
      server.breakUpload = true;
      await expectLater(first.sync(), throwsA(isA<TimeoutException>()));
      await second.sync();
      expect(await b.read(key), isNull);
      server.breakUpload = false;
      await first.sync();
      for (var i = 2; i <= 33; i++) {
        await a.commit({
          key: {'v': i},
        });
        await first.sync();
      }
      await second.sync();
      expect(await b.read(key), {'v': 33});
      final root = jsonDecode(
        utf8.decode(server.files['/dav/base/App/v2/ROOT.json']!),
      );
      server.files.remove(
        '/dav/base/App/v2/datasets/${root['dataset']}/CURRENT.json',
      );
      await expectLater(
        first.sync(initialize: true),
        throwsA(isA<ReplicaHttpException>()),
      );
      expect((await a.status()).remoteRevision, 34);
    },
  );
}
