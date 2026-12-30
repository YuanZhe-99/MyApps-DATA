import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:myapps_data/myapps_data.dart';
import 'package:path/path.dart' as p;

import 'golden/fake_webdav_server.dart';

/// Extended in-memory WebDAV server supporting Nextcloud Chunking NG v2,
/// WebDAV `MOVE`, HTTP `Date`, `Retry-After`, and weak-ETag simulation.
class _ExtendedFakeWebDAVServer extends FakeWebDAVServer {
  final Map<String, Map<String, List<int>>> chunkSessions = {};
  final List<String> methodsSeen = [];
  DateTime? serverDateHeader;
  bool emitWeakLockEtag = false;
  bool rejectMove = false;
  bool rejectChunking = false;
  FutureOr<http.StreamedResponse?> Function(http.BaseRequest request)?
  interceptor;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    methodsSeen.add('${request.method} ${request.url.path}');
    if (interceptor != null) {
      final intercepted = await interceptor!(request);
      if (intercepted != null) return intercepted;
    }

    final path = request.url.path;

    // Nextcloud Chunking NG v2 upload session routes: /remote.php/dav/uploads/<user>/<id>[/...]
    final uploadsIdx = path.indexOf('/remote.php/dav/uploads/');
    if (uploadsIdx != -1) {
      if (rejectChunking) {
        return http.StreamedResponse(Stream.value(utf8.encode('No')), 405);
      }
      final tail = path.substring(uploadsIdx + '/remote.php/dav/uploads/'.length);
      final parts = tail.split('/').where((s) => s.isNotEmpty).toList();
      if (parts.length >= 2) {
        final sessionKey = '${parts[0]}/${parts[1]}';
        if (request.method == 'MKCOL' && parts.length == 2) {
          chunkSessions[sessionKey] = {};
          return http.StreamedResponse(Stream.value(const []), 201);
        }
        if (request.method == 'PUT' && parts.length == 3) {
          final body = await request.finalize().toBytes();
          final session = chunkSessions[sessionKey];
          if (session == null) {
            return http.StreamedResponse(Stream.value(const []), 404);
          }
          session[parts[2]] = body;
          return http.StreamedResponse(Stream.value(const []), 201);
        }
        if (request.method == 'MOVE' &&
            parts.length == 3 &&
            parts[2] == '.file') {
          final session = chunkSessions.remove(sessionKey);
          if (session == null) {
            return http.StreamedResponse(Stream.value(const []), 404);
          }
          final destination = request.headers['Destination'];
          if (destination == null) {
            return http.StreamedResponse(Stream.value(const []), 400);
          }
          final destPath = Uri.parse(destination).path;
          final existing = files[destPath];
          final ifMatch = request.headers['If-Match'];
          if (ifMatch != null && (existing == null || existing.etag != ifMatch)) {
            return http.StreamedResponse(Stream.value(const []), 412);
          }
          if (request.headers['Overwrite'] == 'F' && existing != null) {
            return http.StreamedResponse(Stream.value(const []), 412);
          }
          final assembled = BytesBuilder();
          final chunkNames = session.keys.toList()..sort();
          for (final name in chunkNames) {
            assembled.add(session[name]!);
          }
          seed(destPath, assembled.takeBytes());
          return http.StreamedResponse(
            Stream.value(const []),
            existing == null ? 201 : 204,
            headers: {'etag': files[destPath]!.etag},
          );
        }
        if (request.method == 'DELETE') {
          chunkSessions.remove(sessionKey);
          return http.StreamedResponse(Stream.value(const []), 204);
        }
      }
    }

    // Generic WebDAV MOVE
    if (request.method == 'MOVE') {
      if (rejectMove) {
        return http.StreamedResponse(Stream.value(utf8.encode('No')), 405);
      }
      final src = files[path];
      if (src == null) {
        return http.StreamedResponse(Stream.value(const []), 404);
      }
      final dest = request.headers['Destination'];
      if (dest == null) {
        return http.StreamedResponse(Stream.value(const []), 400);
      }
      final destPath = Uri.parse(dest).path;
      final existing = files[destPath];
      final ifMatch = request.headers['If-Match'];
      if (ifMatch != null && (existing == null || existing.etag != ifMatch)) {
        return http.StreamedResponse(Stream.value(const []), 412);
      }
      if (request.headers['Overwrite'] == 'F' && existing != null) {
        return http.StreamedResponse(Stream.value(const []), 412);
      }
      files.remove(path);
      seed(destPath, src.bytes);
      return http.StreamedResponse(
        Stream.value(const []),
        existing == null ? 201 : 204,
        headers: {'etag': files[destPath]!.etag},
      );
    }

    final response = await super.send(request);
    final headers = Map<String, String>.from(response.headers);
    if (serverDateHeader != null) {
      headers['date'] = HttpDate.format(serverDateHeader!.toUtc());
    }
    if (emitWeakLockEtag &&
        path.endsWith('/.lock') &&
        headers.containsKey('etag')) {
      headers['etag'] = 'W/${headers['etag']}';
    }
    final bytes = await response.stream.toBytes();
    return http.StreamedResponse(
      Stream.value(bytes),
      response.statusCode,
      headers: headers,
    );
  }
}

class _MemStorage implements StorageAdapter {
  _MemStorage(this.dir);
  final Directory dir;
  Map<String, dynamic> config = {};

  @override
  Future<Directory> getAppDir() async => dir;

  @override
  Future<Map<String, dynamic>> readConfig() async => Map.of(config);

  @override
  Future<void> writeConfig(Map<String, dynamic> config) async {
    this.config = Map.of(config);
  }
}

class _Item {
  const _Item(this.id, this.title, this.modifiedAt);
  final String id;
  final String title;
  final DateTime modifiedAt;

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'modifiedAt': modifiedAt.toUtc().toIso8601String(),
  };

  factory _Item.fromJson(Map<String, dynamic> json) => _Item(
    json['id'] as String,
    json['title'] as String,
    DateTime.parse(json['modifiedAt'] as String).toUtc(),
  );
}

List<_Item> _parseItems(String raw) {
  final map = jsonDecode(raw) as Map<String, dynamic>;
  return (map['records'] as List<dynamic>)
      .map((e) => _Item.fromJson(e as Map<String, dynamic>))
      .toList();
}

String _encodeItems(List<_Item> items) =>
    const JsonEncoder.withIndent('  ').convert({
      'records': items.map((e) => e.toJson()).toList(),
    });

DataModule _recordsModule({
  String fileName = 'records.json',
  String moduleId = 'records',
  ModuleImageReferences? referencedImages,
}) {
  return DataModule(
    fileName: fileName,
    moduleId: moduleId,
    validate: (raw) {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic> || decoded['records'] is! List) {
        throw DataFileValidationException(fileName, 'Expected records map');
      }
      _parseItems(raw);
    },
    referencedImages: referencedImages,
    merge: ({
      required String localJson,
      required String remoteJson,
      required String? baseJson,
      required bool autoResolve,
    }) {
      final res = mergeRecords<_Item>(
        local: _parseItems(localJson),
        remote: _parseItems(remoteJson),
        base: baseJson == null ? null : _parseItems(baseJson),
        getId: (i) => i.id,
        getModifiedAt: (i) => i.modifiedAt,
        getDisplayName: (i) => i.title,
        autoResolve: autoResolve,
        serialize: (i) => jsonEncode(i.toJson()),
      );
      if (res.conflicts.isEmpty) {
        return ModuleMergeOutcome(mergedJson: _encodeItems(res.merged));
      }
      return ModuleMergeOutcome(
        conflicts: [
          for (final c in res.conflicts)
            ModuleConflict(
              id: c.id,
              localRecord: c.localRecord,
              remoteRecord: c.remoteRecord,
              displayName: c.displayName,
            ),
        ],
        buildResolvedJson: (choices) {
          final merged = List<_Item>.of(res.merged);
          for (final c in res.conflicts) {
            merged.add(choices[c.id]! as _Item);
          }
          return _encodeItems(merged);
        },
      );
    },
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late _ExtendedFakeWebDAVServer server;
  final fixedNow = DateTime.utc(2026, 12, 13, 10, 0, 0);

  setUp(() async {
    SyncOperationCoordinator.resetForTesting();
    dir = await Directory.systemTemp.createTemp('myapps-data-stability-');
    server = _ExtendedFakeWebDAVServer();
  });

  tearDown(() async {
    SyncOperationCoordinator.resetForTesting();
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  });

  group('P0-01 Safe remote file replacement (Chunking v2 & Staged MOVE)', () {
    test('Nextcloud URL automatically uses Chunking v2 when replacing existing file', () async {
      final config = WebDAVConfig.nextcloud('cloud.test', 'alice', 'pw').copyWith(
        autoSync: false,
      );
      const ncConfig = WebDAVConfig(
        serverUrl: 'https://cloud.test/remote.php/dav/files/alice',
        username: 'alice',
        password: 'pw',
        remotePath: '/MyApp',
      );
      expect(config.serverUrl, ncConfig.serverUrl);

      final t0 = DateTime.utc(2026, 12, 1);
      final t1 = DateTime.utc(2026, 12, 2);
      final base = _encodeItems([_Item('1', 'Old', t0)]);
      final local = _encodeItems([_Item('1', 'Updated', t1)]);
      final remotePath = '/remote.php/dav/files/alice/MyApp/records.json';

      await File(p.join(dir.path, 'records.json')).writeAsString(local);
      await Directory(p.join(dir.path, '.sync_base')).create(recursive: true);
      await File(p.join(dir.path, '.sync_base', 'records.json')).writeAsString(base);
      server.seed(remotePath, base);

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final result = await engine.sync(ncConfig);
      expect(result.success, isTrue, reason: result.error);
      expect(server.readText(remotePath), contains('Updated'));
      expect(
        server.methodsSeen.any((m) => m.startsWith('MKCOL /remote.php/dav/uploads/alice/')),
        isTrue,
      );
      expect(
        server.methodsSeen.any((m) => m.startsWith('MOVE /remote.php/dav/uploads/alice/')),
        isTrue,
      );
      expect(server.chunkSessions, isEmpty);
    });

    test('interrupted Chunking v2 upload leaves previous server file intact', () async {
      const ncConfig = WebDAVConfig(
        serverUrl: 'https://cloud.test/remote.php/dav/files/alice',
        username: 'alice',
        password: 'pw',
        remotePath: '/MyApp',
      );
      final t0 = DateTime.utc(2026, 12, 1);
      final t1 = DateTime.utc(2026, 12, 2);
      final base = _encodeItems([_Item('1', 'PreviousComplete', t0)]);
      final local = _encodeItems([_Item('1', 'NewVersion', t1)]);
      final remotePath = '/remote.php/dav/files/alice/MyApp/records.json';

      await File(p.join(dir.path, 'records.json')).writeAsString(local);
      await Directory(p.join(dir.path, '.sync_base')).create(recursive: true);
      await File(p.join(dir.path, '.sync_base', 'records.json')).writeAsString(base);
      server.seed(remotePath, base);

      // Drop connection mid-chunk upload before MOVE.
      server.interceptor = (req) {
        if (req.method == 'PUT' && req.url.path.contains('/uploads/')) {
          throw const SocketException('App killed mid-upload');
        }
        return null;
      };

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final result = await engine.sync(ncConfig);
      expect(result.success, isFalse);
      // Server still holds the intact previous version (no truncation!).
      expect(server.readText(remotePath), base);
    });

    test('stagedMove replaces atomically and falls back when MOVE returns 405', () async {
      const cfg = WebDAVConfig(
        serverUrl: 'https://dav.test/root',
        username: 'u',
        password: 'p',
        remotePath: '/MyApp',
      );
      final t0 = DateTime.utc(2026, 12, 1);
      final t1 = DateTime.utc(2026, 12, 2);
      final base = _encodeItems([_Item('1', 'Base', t0)]);
      final local = _encodeItems([_Item('1', 'Local', t1)]);
      const remotePath = '/root/MyApp/records.json';

      await File(p.join(dir.path, 'records.json')).writeAsString(local);
      await Directory(p.join(dir.path, '.sync_base')).create(recursive: true);
      await File(p.join(dir.path, '.sync_base', 'records.json')).writeAsString(base);
      server.seed(remotePath, base);
      server.rejectMove = true;

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        safeUploadStrategy: SafeUploadStrategy.stagedMove,
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final res = await engine.sync(cfg);
      expect(res.success, isTrue, reason: res.error);
      expect(server.readText(remotePath), local);
      expect(server.methodsSeen.any((m) => m.startsWith('MOVE ')), isTrue);
    });
  });

  group('P0-02 & P0-03 Sync Journal & Uncertain Write Reconciliation', () {
    test('T04: PUT writes on server then times out -> reconciliation confirms success', () async {
      const cfg = WebDAVConfig(
        serverUrl: 'https://dav.test/root',
        username: 'u',
        password: 'p',
        remotePath: '/MyApp',
      );
      final t0 = DateTime.utc(2026, 12, 1);
      final t1 = DateTime.utc(2026, 12, 2);
      final base = _encodeItems([_Item('1', 'Base', t0)]);
      final local = _encodeItems([_Item('1', 'LocalEdit', t1)]);
      const remotePath = '/root/MyApp/records.json';

      await File(p.join(dir.path, 'records.json')).writeAsString(local);
      await Directory(p.join(dir.path, '.sync_base')).create(recursive: true);
      await File(p.join(dir.path, '.sync_base', 'records.json')).writeAsString(base);
      server.seed(remotePath, base);

      var dataPuts = 0;
      server.interceptor = (req) async {
        if (req.method == 'PUT' && req.url.path == remotePath) {
          dataPuts++;
          // Server ACTUALLY persists the body, then connection times out before response!
          final bytes = await req.finalize().toBytes();
          server.seed(remotePath, bytes);
          throw TimeoutException('Response lost after server commit');
        }
        return null;
      };

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final result = await engine.sync(cfg);
      expect(result.success, isTrue, reason: result.error);
      expect(dataPuts, greaterThanOrEqualTo(1));
      // Base was advanced after confirming remote SHA-256 matches!
      expect(
        await File(p.join(dir.path, '.sync_base', 'records.json')).readAsString(),
        local,
      );
      final diags = await engine.readDiagnostics();
      expect(
        diags.any((e) => e.event == 'UncertainWriteConfirmedOnRemote'),
        isTrue,
      );
    });

    test('T05: leftover uncertainWrite journal reconciles on next app launch', () async {
      const cfg = WebDAVConfig(
        serverUrl: 'https://dav.test/root',
        username: 'u',
        password: 'p',
        remotePath: '/MyApp',
      );
      final t0 = DateTime.utc(2026, 12, 1);
      final t1 = DateTime.utc(2026, 12, 2);
      final base = _encodeItems([_Item('1', 'Base', t0)]);
      final committed = _encodeItems([_Item('1', 'Committed', t1)]);
      const remotePath = '/root/MyApp/records.json';

      await File(p.join(dir.path, 'records.json')).writeAsString(committed);
      await Directory(p.join(dir.path, '.sync_base')).create(recursive: true);
      await File(p.join(dir.path, '.sync_base', 'records.json')).writeAsString(base);
      server.seed(remotePath, committed);

      final endpoint = SyncEndpointIdentity.fromConfig(cfg, defaultRemotePath: '/MyApp');
      const store = SyncJournalStore();
      await store.ensureEndpointNamespace(dir, endpoint, const ['records.json']);
      await store.writeJournal(
        dir,
        SyncJournalEntry(
          transactionId: 'tx-crashed',
          operationKind: SyncOperationKind.sync,
          endpointId: endpoint.fingerprint,
          configGeneration: 0,
          startedAt: fixedNow,
          updatedAt: fixedNow,
          modules: {
            'records.json': SyncModuleCheckpoint(
              moduleId: 'records',
              fileName: 'records.json',
              phase: SyncModulePhase.uncertainWrite,
              localHash: sha256Hex(committed),
              remoteHash: sha256Hex(base),
              baseHash: sha256Hex(base),
              targetHash: sha256Hex(committed),
            ),
          },
        ),
      );

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final result = await engine.sync(cfg);
      expect(result.success, isTrue, reason: result.error);
      expect(await store.readJournal(dir), isNull);
      expect(
        await File(p.join(dir.path, '.sync_base', 'records.json')).readAsString(),
        committed,
      );
      final diags = await engine.readDiagnostics();
      expect(
        diags.any((e) => e.event == 'InterruptedWriteConfirmedOnRemote'),
        isTrue,
      );
    });
  });

  group('P0-04, P0-05, P1-16, P1-17 Conflict Finalize Safety', () {
    const cfg = WebDAVConfig(
      serverUrl: 'https://dav.test/root',
      username: 'u',
      password: 'p',
      remotePath: '/MyApp',
    );
    const remotePath = '/root/MyApp/records.json';

    test('T13: remote adds record Y during conflict dialog -> finalize re-merges and preserves Y', () async {
      final t0 = DateTime.utc(2026, 12, 1);
      final t1 = DateTime.utc(2026, 12, 2);
      final t2 = DateTime.utc(2026, 12, 3);
      final base = _encodeItems([_Item('1', 'Base', t0)]);
      final local = _encodeItems([_Item('1', 'LocalX', t1)]);
      final remote = _encodeItems([_Item('1', 'RemoteX', t2)]);

      await File(p.join(dir.path, 'records.json')).writeAsString(local);
      await Directory(p.join(dir.path, '.sync_base')).create(recursive: true);
      await File(p.join(dir.path, '.sync_base', 'records.json')).writeAsString(base);
      server.seed(remotePath, remote);

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final syncRes = await engine.sync(cfg);
      expect(syncRes.hasConflicts, isTrue);
      expect(await engine.readPersistedConflicts(), hasLength(1));

      // Another device adds record '2' while conflict dialog is open!
      server.seed(
        remotePath,
        _encodeItems([_Item('1', 'RemoteX', t2), _Item('2', 'AddedByOtherDevice', t2)]),
      );

      final conflict = syncRes.pending!.allConflicts.single;
      final ok = await engine.finalizePendingSync(cfg, syncRes.pending!, {
        'records': {conflict.resolutionKey: conflict.localRecord},
      });
      expect(ok, isTrue);

      final finalItems = _parseItems(server.readText(remotePath)!);
      final byId = {for (final i in finalItems) i.id: i.title};
      expect(byId['1'], 'LocalX');
      expect(byId['2'], 'AddedByOtherDevice');
      expect(await engine.readPersistedConflicts(), isEmpty);
    });

    test('remote mutates the conflicted record X itself -> finalize aborts without overwriting', () async {
      final t0 = DateTime.utc(2026, 12, 1);
      final t1 = DateTime.utc(2026, 12, 2);
      final t2 = DateTime.utc(2026, 12, 3);
      final t3 = DateTime.utc(2026, 12, 4);
      final base = _encodeItems([_Item('1', 'Base', t0)]);
      final local = _encodeItems([_Item('1', 'LocalX', t1)]);
      final remote = _encodeItems([_Item('1', 'RemoteX', t2)]);

      await File(p.join(dir.path, 'records.json')).writeAsString(local);
      await Directory(p.join(dir.path, '.sync_base')).create(recursive: true);
      await File(p.join(dir.path, '.sync_base', 'records.json')).writeAsString(base);
      server.seed(remotePath, remote);

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final syncRes = await engine.sync(cfg);
      expect(syncRes.hasConflicts, isTrue);

      // Remote changes conflicted record '1' again before user submits!
      final unseenRemote = _encodeItems([_Item('1', 'RemoteX_V2_Unseen', t3)]);
      server.seed(remotePath, unseenRemote);

      final conflict = syncRes.pending!.allConflicts.single;
      final ok = await engine.finalizePendingSync(cfg, syncRes.pending!, {
        'records': {conflict.resolutionKey: conflict.localRecord},
      });
      expect(ok, isFalse);
      expect(server.readText(remotePath), unseenRemote);
    });

    test('P1-17: incomplete resolutions map is rejected without mutating files', () async {
      final t0 = DateTime.utc(2026, 12, 1);
      final t1 = DateTime.utc(2026, 12, 2);
      final t2 = DateTime.utc(2026, 12, 3);
      final base = _encodeItems([_Item('1', 'Base', t0)]);
      final local = _encodeItems([_Item('1', 'LocalX', t1)]);
      final remote = _encodeItems([_Item('1', 'RemoteX', t2)]);

      await File(p.join(dir.path, 'records.json')).writeAsString(local);
      await Directory(p.join(dir.path, '.sync_base')).create(recursive: true);
      await File(p.join(dir.path, '.sync_base', 'records.json')).writeAsString(base);
      server.seed(remotePath, remote);

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final syncRes = await engine.sync(cfg);
      final ok = await engine.finalizePendingSync(cfg, syncRes.pending!, {
        'records': const {},
      });
      expect(ok, isFalse);
      expect(server.readText(remotePath), remote);
    });
  });

  group('P0-06, P0-07, P2-01, P2-02, P2-04 Lock Ownership & Heartbeat Safety', () {
    const cfg = WebDAVConfig(
      serverUrl: 'https://dav.test/root',
      username: 'u',
      password: 'p',
      remotePath: '/MyApp',
    );

    test('P0-06: active lock with same clientId but different token blocks', () async {
      await Directory(p.join(dir.path, '.sync_base')).create(recursive: true);
      await File(p.join(dir.path, '.sync_base', 'client_id.txt')).writeAsString('same-client');
      await File(p.join(dir.path, 'records.json')).writeAsString(_encodeItems([]));
      server.seed(
        '/root/MyApp/.lock',
        jsonEncode({
          'clientId': 'same-client',
          'token': 'other-active-session-token',
          'startedAt': fixedNow.toIso8601String(),
          'updatedAt': fixedNow.toIso8601String(),
          'ttlSeconds': 60,
        }),
      );

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final res = await engine.sync(cfg);
      expect(res.success, isFalse);
      expect(res.errorCategory, SyncErrorCategory.remoteLocked);
    });

    test('P2-04: server Date header protects active lock when client clock is skewed ahead', () async {
      await File(p.join(dir.path, 'records.json')).writeAsString(_encodeItems([]));
      // Remote lock was updated at 10:00 UTC. Server Date says it is 10:00:10 UTC
      // (lock is still fresh!), even though local client clock is 5 minutes ahead!
      server.serverDateHeader = DateTime.utc(2026, 12, 13, 10, 0, 10);
      server.seed(
        '/root/MyApp/.lock',
        jsonEncode({
          'clientId': 'other-device',
          'token': 'other-token',
          'startedAt': DateTime.utc(2026, 12, 13, 10, 0, 0).toIso8601String(),
          'updatedAt': DateTime.utc(2026, 12, 13, 10, 0, 0).toIso8601String(),
          'ttlSeconds': 60,
        }),
      );

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => DateTime.utc(2026, 12, 13, 10, 5, 0), // 5 min skewed ahead!
      );

      final res = await engine.sync(cfg);
      expect(res.success, isFalse);
      expect(res.errorCategory, SyncErrorCategory.remoteLocked);
    });

    test('P2-01: rejectCorruptRemoteLock refuses to overwrite corrupt .lock', () async {
      await File(p.join(dir.path, 'records.json')).writeAsString(_encodeItems([]));
      server.seed('/root/MyApp/.lock', '{corrupt');

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        rejectCorruptRemoteLock: true,
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final res = await engine.sync(cfg);
      expect(res.success, isFalse);
      expect(res.errorCategory, SyncErrorCategory.invalidData);
    });

    test('P0-07: heartbeat lock loss aborts upload and marks lease lost', () async {
      final t0 = DateTime.utc(2026, 12, 1);
      final t1 = DateTime.utc(2026, 12, 2);
      final base = _encodeItems([_Item('1', 'Base', t0)]);
      final local = _encodeItems([_Item('1', 'Local', t1)]);
      await File(p.join(dir.path, 'records.json')).writeAsString(local);
      await Directory(p.join(dir.path, '.sync_base')).create(recursive: true);
      await File(p.join(dir.path, '.sync_base', 'records.json')).writeAsString(base);
      server.seed('/root/MyApp/records.json', base);

      final putStarted = Completer<void>();
      final heartbeatSawForeign = Completer<void>();
      final uploadGate = Completer<void>();
      var foreignSeeded = false;
      server.interceptor = (req) async {
        if (req.method == 'GET' &&
            req.url.path.endsWith('/.lock') &&
            foreignSeeded &&
            !heartbeatSawForeign.isCompleted) {
          heartbeatSawForeign.complete();
        }
        if (req.method == 'PUT' && req.url.path.endsWith('/records.json')) {
          // While PUT is in flight, another device steals the lock.
          server.seed(
            '/root/MyApp/.lock',
            jsonEncode({
              'clientId': 'foreign',
              'token': 'foreign-tok',
              'startedAt': fixedNow.toIso8601String(),
              'updatedAt': fixedNow.toIso8601String(),
              'ttlSeconds': 60,
            }),
          );
          foreignSeeded = true;
          if (!putStarted.isCompleted) putStarted.complete();
          await uploadGate.future;
          // Return 204 while foreign holds the lock.
          server.seed('/root/MyApp/records.json', _encodeItems([_Item('1', 'Foreign', t1)]));
          return http.StreamedResponse(Stream.value(const []), 204);
        }
        return null;
      };

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(milliseconds: 20),
        ),
        clock: () => fixedNow,
      );

      final syncFuture = engine.sync(cfg);
      await putStarted.future;
      await heartbeatSawForeign.future;
      // Give the heartbeat handler a microtask to process the foreign lock.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      uploadGate.complete();
      final res = await syncFuture;
      expect(res.success, isFalse);
      expect(res.errorCategory, SyncErrorCategory.remoteLocked);
    });
  });

  group('P0-08, P0-09, P0-10, P0-11, P0-12, P1-15 Guardrails', () {
    const cfg = WebDAVConfig(
      serverUrl: 'https://dav.test/root',
      username: 'u',
      password: 'p',
      remotePath: '/MyApp',
    );

    test('P0-08: conditionalDataUploads sends If-Match and re-merges on 412', () async {
      final t0 = DateTime.utc(2026, 12, 1);
      final t1 = DateTime.utc(2026, 12, 2);
      final base = _encodeItems([_Item('1', 'Base', t0)]);
      final local = _encodeItems([_Item('1', 'Local1', t1)]);
      const remotePath = '/root/MyApp/records.json';

      await File(p.join(dir.path, 'records.json')).writeAsString(local);
      await Directory(p.join(dir.path, '.sync_base')).create(recursive: true);
      await File(p.join(dir.path, '.sync_base', 'records.json')).writeAsString(base);
      server.seed(remotePath, base);

      var racedOnce = false;
      String? seenIfMatch;
      server.interceptor = (req) {
        if (req.method == 'PUT' && req.url.path == remotePath && !racedOnce) {
          racedOnce = true;
          seenIfMatch = req.headers['If-Match'];
          // Another device adds record '2' right before our PUT!
          server.seed(
            remotePath,
            _encodeItems([_Item('1', 'Base', t0), _Item('2', 'Remote2', t1)]),
          );
        }
        return null;
      };

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        conditionalDataUploads: true,
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final res = await engine.sync(cfg);
      expect(res.success, isTrue, reason: res.error);
      expect(seenIfMatch, isNotNull);
      final items = _parseItems(server.readText(remotePath)!);
      expect(items.map((i) => i.id).toSet(), {'1', '2'});
    });

    test('P0-09 / T12: concurrent local file creation during remote-only download merges instead of overwriting', () async {
      final t1 = DateTime.utc(2026, 12, 2);
      const remotePath = '/root/MyApp/records.json';
      server.seed(remotePath, _encodeItems([_Item('R', 'FromRemote', t1)]));

      final localFile = File(p.join(dir.path, 'records.json'));
      server.interceptor = (req) async {
        if (req.method == 'GET' && req.url.path == remotePath) {
          // User creates local file while download is in flight!
          await localFile.writeAsString(_encodeItems([_Item('L', 'FromLocal', t1)]));
        }
        return null;
      };

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final res = await engine.sync(cfg);
      expect(res.success, isTrue, reason: res.error);
      final items = _parseItems(await localFile.readAsString());
      expect(items.map((i) => i.id).toSet(), {'L', 'R'});
    });

    test('P0-10 / T22: invalid remote HTML is rejected on remote-only download', () async {
      server.seed('/root/MyApp/records.json', '<html>Bad Gateway</html>');
      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final res = await engine.sync(cfg);
      expect(res.success, isFalse);
      expect(res.errorCategory, SyncErrorCategory.invalidData);
      expect(await File(p.join(dir.path, 'records.json')).exists(), isFalse);
    });

    test('P0-11: switching endpoints isolates .sync_base namespaces cleanly', () async {
      const cfgA = WebDAVConfig(
        serverUrl: 'https://server-a.test/dav',
        username: 'alice',
        password: 'p',
        remotePath: '/MyApp',
      );
      const cfgB = WebDAVConfig(
        serverUrl: 'https://server-b.test/dav',
        username: 'bob',
        password: 'p',
        remotePath: '/MyApp',
      );
      final t0 = DateTime.utc(2026, 12, 1);
      final dataA = _encodeItems([_Item('A1', 'OnlyOnA', t0)]);
      await File(p.join(dir.path, 'records.json')).writeAsString(dataA);
      final recoveryReasons = <String>[];

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        onCreateRecoveryPoint: recoveryReasons.add,
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      // Sync with server A -> base holds A1.
      expect((await engine.sync(cfgA)).success, isTrue);
      expect(
        await File(p.join(dir.path, '.sync_base', 'records.json')).readAsString(),
        dataA,
      );

      // Server B has its own record B1 (and does NOT have A1).
      // If server A's base leaked into server B, A1 would be treated as deleted!
      server.seed('/dav/MyApp/records.json', _encodeItems([_Item('B1', 'OnB', t0)]));
      final resB = await engine.sync(cfgB);
      expect(resB.success, isTrue, reason: resB.error);
      expect(recoveryReasons, contains('endpointSwitch'));

      // Both A1 and B1 survive because server B started with a clean base!
      final mergedIds = _parseItems(
        await File(p.join(dir.path, 'records.json')).readAsString(),
      ).map((i) => i.id).toSet();
      expect(mergedIds, {'A1', 'B1'});
    });

    test('P0-12 / T20: sudden empty remote dataset triggers mass-deletion protection', () async {
      final t0 = DateTime.utc(2026, 12, 1);
      final items = [for (var i = 0; i < 25; i++) _Item('id-$i', 'Item $i', t0)];
      final full = _encodeItems(items);
      final empty = _encodeItems(const []);

      await File(p.join(dir.path, 'records.json')).writeAsString(full);
      await Directory(p.join(dir.path, '.sync_base')).create(recursive: true);
      await File(p.join(dir.path, '.sync_base', 'records.json')).writeAsString(full);
      server.seed('/root/MyApp/records.json', empty);

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final res = await engine.sync(cfg);
      expect(res.success, isFalse);
      expect(res.hasDataAnomaly, isTrue);
      expect(res.errorCategory, SyncErrorCategory.dataAnomaly);
      // Local data untouched!
      expect(
        _parseItems(await File(p.join(dir.path, 'records.json')).readAsString()),
        hasLength(25),
      );
    });

    test('P2-08 / T21: sudden multi-module remote 404 is blocked instead of blind re-upload', () async {
      final t0 = DateTime.utc(2026, 12, 1);
      final m1 = _recordsModule(fileName: 'm1.json', moduleId: 'm1');
      final m2 = _recordsModule(fileName: 'm2.json', moduleId: 'm2');
      final data = _encodeItems([_Item('1', 'Keep', t0)]);

      await File(p.join(dir.path, 'm1.json')).writeAsString(data);
      await File(p.join(dir.path, 'm2.json')).writeAsString(data);

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([m1, m2]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      // Initial sync succeeds and records both modules as synced.
      expect((await engine.sync(cfg)).success, isTrue);

      // Server external storage unmounts -> both files return 404!
      server.files.remove('/root/MyApp/m1.json');
      server.files.remove('/root/MyApp/m2.json');

      final res = await engine.sync(cfg);
      expect(res.success, isFalse);
      expect(res.hasDataAnomaly, isTrue);
      expect(res.errorCategory, SyncErrorCategory.dataAnomaly);
      expect(server.exists('/root/MyApp/m1.json'), isFalse);
      expect(server.exists('/root/MyApp/m2.json'), isFalse);
    });

    test('P1-15 / T19: corrupted base snapshot aborts merge instead of no-base LWW', () async {
      final t1 = DateTime.utc(2026, 12, 2);
      await File(p.join(dir.path, 'records.json'))
          .writeAsString(_encodeItems([_Item('1', 'Local', t1)]));
      server.seed('/root/MyApp/records.json', _encodeItems([_Item('1', 'Remote', t1)]));
      await Directory(p.join(dir.path, '.sync_base')).create(recursive: true);
      await File(p.join(dir.path, '.sync_base', 'records.json')).writeAsString('{corrupt');

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([_recordsModule()]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final res = await engine.sync(cfg);
      expect(res.success, isFalse);
      expect(res.hasDataAnomaly, isTrue);
      expect(res.errorCategory, SyncErrorCategory.dataAnomaly);
    });
  });

  group('P1-01..P1-08 & P2-24 AutoSyncScheduler Hardening', () {
    test('P1-01: save during in-flight sync triggers one coalesced follow-up sync', () async {
      final firstGate = Completer<void>();
      var calls = 0;
      final scheduler = AutoSyncScheduler(
        isAutoSyncActive: () async => true,
        runSync: () async {
          calls++;
          if (calls == 1) await firstGate.future;
          return const AutoSyncResult(success: true);
        },
        debounceDuration: const Duration(milliseconds: 10),
      );

      scheduler.start();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);

      // Edit saved while sync #1 is running!
      scheduler.notifySaved();
      scheduler.notifySaved();
      expect(scheduler.hasPendingLocalChanges, isTrue);

      firstGate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(calls, 2);
      expect(scheduler.hasPendingLocalChanges, isFalse);
      scheduler.stop();
    });

    test('P1-02: continuous saves trigger sync at maxDebounceWait instead of starving', () {
      FakeAsync().run((async) {
        var calls = 0;
        final scheduler = AutoSyncScheduler(
          isAutoSyncActive: () async => true,
          runSync: () async {
            calls++;
            return const AutoSyncResult(success: true);
          },
          debounceDuration: const Duration(seconds: 30),
          maxDebounceWait: const Duration(seconds: 60),
          clock: () => async.getClock(DateTime.utc(2026, 12, 13)).now(),
        );
        scheduler.start();
        async.flushMicrotasks();
        calls = 0;

        // Save every 10 seconds for 70 seconds -> normal 30s debounce would
        // NEVER fire, but maxDebounceWait (60s) guarantees sync!
        for (var i = 0; i < 7; i++) {
          scheduler.notifySaved();
          async.elapse(const Duration(seconds: 10));
        }
        async.flushMicrotasks();
        expect(calls, greaterThanOrEqualTo(1));
        scheduler.stop();
      });
    });

    test('P1-03 / T01: dirty state persists across scheduler restart', () async {
      final storage = _MemStorage(dir);
      final s1 = AutoSyncScheduler(
        storage: storage,
        isAutoSyncActive: () async => false,
        runSync: () async => const AutoSyncResult(success: true),
        debounceDuration: const Duration(hours: 1),
      );
      s1.start();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      s1.notifySaved();
      await s1.drain(flushDirty: false);
      s1.stop();

      final s2 = AutoSyncScheduler(
        storage: storage,
        isAutoSyncActive: () async => false,
        runSync: () async => const AutoSyncResult(success: true),
      );
      await s2.restorePersistedState();
      expect(s2.hasPendingLocalChanges, isTrue);
      expect(s2.healthState, SyncHealthState.pendingChanges);
    });

    test('P1-05 / T34: stop() cancels active sync and ignores stale completion', () async {
      final gate = Completer<void>();
      var cancelCalled = false;
      var statusNotified = 0;
      final scheduler = AutoSyncScheduler(
        isAutoSyncActive: () async => true,
        runSync: () async {
          await gate.future;
          return const AutoSyncResult(success: false, error: 'stale failure');
        },
        onCancelSync: () => cancelCalled = true,
      );
      scheduler.addOnStatusChanged(() => statusNotified++);
      scheduler.start();
      await Future<void>.delayed(Duration.zero);

      scheduler.stop();
      expect(cancelCalled, isTrue);
      final before = statusNotified;
      gate.complete();
      await Future<void>.delayed(Duration.zero);

      expect(scheduler.lastError, isNull);
      expect(statusNotified, before);
    });

    test('P1-07 & P1-08: retryable failure honors Retry-After and network restore triggers recovery', () {
      FakeAsync().run((async) {
        var calls = 0;
        final controller = StreamController<bool>.broadcast();
        final scheduler = AutoSyncScheduler(
          isAutoSyncActive: () async => true,
          connectivityStream: controller.stream,
          connectivityDebounce: const Duration(seconds: 2),
          retryBackoffSteps: const [Duration(seconds: 5), Duration(seconds: 15)],
          runSync: () async {
            calls++;
            if (calls == 1) {
              return const AutoSyncResult(
                success: false,
                error: 'HTTP 429',
                errorCategory: SyncErrorCategory.rateLimited,
                retryAfter: Duration(seconds: 20),
              );
            }
            if (calls == 2) {
              return const AutoSyncResult(
                success: false,
                error: 'SocketException',
                errorCategory: SyncErrorCategory.networkUnavailable,
              );
            }
            return const AutoSyncResult(success: true);
          },
          clock: () => async.getClock(DateTime.utc(2026, 12, 13)).now(),
        );

        scheduler.start();
        async.flushMicrotasks();
        expect(calls, 1);
        // Backoff respects Retry-After (20s > 5s step).
        async.elapse(const Duration(seconds: 19));
        expect(calls, 1);
        async.elapse(const Duration(seconds: 1));
        async.flushMicrotasks();
        expect(calls, 2);
        expect(scheduler.healthState, SyncHealthState.waitingForNetwork);

        // Network returns -> debounced 2s then immediately recovers!
        controller.add(true);
        async.elapse(const Duration(seconds: 2));
        async.flushMicrotasks();
        expect(calls, 3);
        expect(scheduler.healthState, SyncHealthState.synced);

        scheduler.stop();
        controller.close();
      });
    });

    test('P2-24: throwing listener does not block other listeners or corrupt sync status', () async {
      var goodReloadCalled = 0;
      var goodStatusCalled = 0;
      final scheduler = AutoSyncScheduler(
        isAutoSyncActive: () async => true,
        runSync: () async => const AutoSyncResult(success: true),
        consumeLocalDataChanged: () => true,
      );
      scheduler.addOnLocalDataChanged(() => throw StateError('disposed widget'));
      scheduler.addOnLocalDataChanged(() => goodReloadCalled++);
      scheduler.addOnStatusChanged(() => throw StateError('bad status listener'));
      scheduler.addOnStatusChanged(() => goodStatusCalled++);

      scheduler.start();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(goodReloadCalled, 1);
      expect(goodStatusCalled, greaterThan(0));
      expect(scheduler.lastError, isNull);
      scheduler.stop();
    });
  });

  group('P1-09, P1-10, P1-12, P1-13, P1-14 Merge Hardening', () {
    test('P1-14: duplicate or empty record IDs throw DuplicateRecordIdException', () {
      final t0 = DateTime.utc(2026, 12, 1);
      expect(
        () => mergeRecords<_Item>(
          local: [_Item('1', 'A', t0), _Item('1', 'B', t0)],
          remote: const [],
          base: const [],
          getId: (i) => i.id,
          getModifiedAt: (i) => i.modifiedAt,
          getDisplayName: (i) => i.title,
        ),
        throwsA(isA<DuplicateRecordIdException>()),
      );
      expect(
        () => mergeRecords<_Item>(
          local: [_Item('', 'Blank', t0)],
          remote: const [],
          base: const [],
          getId: (i) => i.id,
          getModifiedAt: (i) => i.modifiedAt,
          getDisplayName: (i) => i.title,
        ),
        throwsA(isA<DuplicateRecordIdException>()),
      );
    });

    test('P1-12 & P1-13: contentEquals detects clock-rollback edits and ignores key order', () {
      final tBase = DateTime.utc(2026, 12, 5);
      final tRolledBack = DateTime.utc(2026, 12, 1); // earlier than base!
      final res = mergeRecords<_Item>(
        local: [_Item('1', 'EditedDespiteClockRollback', tRolledBack)],
        remote: [_Item('1', 'Original', tBase)],
        base: [_Item('1', 'Original', tBase)],
        getId: (i) => i.id,
        getModifiedAt: (i) => i.modifiedAt,
        getDisplayName: (i) => i.title,
        contentEquals: (a, b) => a.title == b.title,
      );
      expect(res.conflicts, isEmpty);
      expect(res.merged.single.title, 'EditedDespiteClockRollback');

      expect(
        canonicalJsonEncode({'b': 1, 'a': 2, 'modifiedAt': 'x'}, ignoredKeys: {'modifiedAt'}),
        canonicalJsonEncode({'a': 2, 'b': 1, 'modifiedAt': 'y'}, ignoredKeys: {'modifiedAt'}),
      );
    });

    test('P1-09 & P1-10: strict no-base and delete-vs-modify conflict modes', () {
      final t0 = DateTime.utc(2026, 12, 1);
      final t1 = DateTime.utc(2026, 12, 2);
      final noBase = mergeRecords<_Item>(
        local: [_Item('1', 'Local', t1)],
        remote: [_Item('1', 'Remote', t1)],
        base: null,
        getId: (i) => i.id,
        getModifiedAt: (i) => i.modifiedAt,
        getDisplayName: (i) => i.title,
        contentEquals: (a, b) => a.title == b.title,
        conflictOnNoBaseDivergence: true,
      );
      expect(noBase.conflicts, hasLength(1));
      expect(noBase.conflicts.single.kind, RecordConflictKind.noBaseDivergence);

      final delMod = mergeRecords<_Item>(
        local: const [],
        remote: [_Item('1', 'EditedOnRemote', t1)],
        base: [_Item('1', 'Base', t0)],
        getId: (i) => i.id,
        getModifiedAt: (i) => i.modifiedAt,
        getDisplayName: (i) => i.title,
        conflictOnDeleteModify: true,
      );
      expect(delMod.deletionConflicts, hasLength(1));
      expect(
        delMod.deletionConflicts.single.kind,
        RecordConflictKind.localDeletedRemoteModified,
      );
      expect(delMod.hasAnyConflicts, isTrue);
    });
  });

  group('P1-20, P1-21, P2-11..P2-17, SecretExchange Hardening', () {
    test('P1-20 / T26: BackupEngine.restoreBackup cancels and drains in-flight sync', () async {
      final t0 = DateTime.utc(2026, 12, 1);
      final t1 = DateTime.utc(2026, 12, 2);
      final mod = _recordsModule();
      final storage = _MemStorage(dir);
      final initial = _encodeItems([_Item('1', 'BackupGood', t0)]);
      await File(p.join(dir.path, 'records.json')).writeAsString(initial);

      final backupEngine = BackupEngine(
        storage: storage,
        modules: ModuleRegistry([mod]),
        defaultRemotePath: '/MyApp',
      );
      final bundle = await backupEngine.createBackup();
      expect(bundle, isNotNull);

      // Start a sync that blocks during GET while restore runs!
      final syncGate = Completer<void>();
      final syncReachedRemote = Completer<void>();
      server.seed('/root/MyApp/records.json', _encodeItems([_Item('1', 'StaleRemote', t1)]));
      server.interceptor = (req) async {
        if (req.method == 'GET' && req.url.path.endsWith('/records.json')) {
          syncReachedRemote.complete();
          await syncGate.future;
        }
        return null;
      };

      final syncEngine = WebDavSyncEngine(
        storage: storage,
        modules: ModuleRegistry([mod]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      const cfg = WebDAVConfig(
        serverUrl: 'https://dav.test/root',
        username: 'u',
        password: 'p',
        remotePath: '/MyApp',
      );
      final syncFuture = syncEngine.sync(cfg);
      await syncReachedRemote.future;

      final restoreFuture = backupEngine.restoreBackup(bundle!);
      // Release the blocked HTTP response; cancelled sync must NOT overwrite restore!
      syncGate.complete();

      final restoreResult = await restoreFuture;
      final syncResult = await syncFuture;
      expect(restoreResult.ok, isTrue);
      expect(syncResult.success, isFalse);
      expect(syncResult.errorCategory, SyncErrorCategory.cancelled);
      expect(
        jsonDecode(await File(p.join(dir.path, 'records.json')).readAsString()),
        jsonDecode(initial),
      );
    });

    test('P1-20: ZipTransfer.importZip drains active sync and invalidates stale journal', () async {
      final mod = _recordsModule();
      final storage = _MemStorage(dir);
      final good = _encodeItems([_Item('1', 'FromZip', DateTime.utc(2026, 12, 1))]);
      final archive = Archive()
        ..addFile(ArchiveFile('records.json', utf8.encode(good).length, utf8.encode(good)));
      final zipFile = File(p.join(dir.path, 'in.zip'));
      await zipFile.writeAsBytes(ZipEncoder().encode(archive));

      const store = SyncJournalStore();
      await store.writePendingConflicts(dir, [
        PersistedPendingConflict(
          moduleId: 'records',
          fileName: 'records.json',
          conflictIds: const ['1'],
          localHash: 'a',
          remoteHash: 'b',
          detectedAt: fixedNow,
        ),
      ]);

      final zip = ZipTransfer(
        storage: storage,
        modules: ModuleRegistry([mod]),
        archiveNamePrefix: 'test_',
      );
      expect(await zip.importZip(zipFile.path), isTrue);
      expect(await store.readPendingConflicts(dir), isEmpty);
    });

    test('P1-21: two-phase forceDownload leaves module 1 untouched if module 2 fails validation', () async {
      final m1 = _recordsModule(fileName: 'm1.json', moduleId: 'm1');
      final m2 = _recordsModule(fileName: 'm2.json', moduleId: 'm2');
      final old1 = _encodeItems([_Item('old', 'KeepMe', DateTime.utc(2026, 12, 1))]);
      await File(p.join(dir.path, 'm1.json')).writeAsString(old1);

      server.seed('/root/MyApp/m1.json', _encodeItems([_Item('new', 'New', DateTime.utc(2026, 12, 2))]));
      server.seed('/root/MyApp/m2.json', '{"wrongShape": true}');

      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([m1, m2]),
        defaultRemotePath: '/MyApp',
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      final res = await engine.forceDownload(
        const WebDAVConfig(
          serverUrl: 'https://dav.test/root',
          username: 'u',
          password: 'p',
          remotePath: '/MyApp',
        ),
      );
      expect(res.success, isFalse);
      // m1.json was NOT overwritten because m2.json failed Phase 1 validation!
      expect(await File(p.join(dir.path, 'm1.json')).readAsString(), old1);
    });

    test('P2-11 & P2-12: XML PROPFIND parser handles namespaces, entities, collections & status', () {
      const xml = '''
<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:">
  <D:response>
    <D:href>/dav/MyApp/images</D:href>
    <D:propstat>
      <D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
      <D:status>HTTP/1.1 200 OK</D:status>
    </D:propstat>
  </D:response>
  <D:response>
    <D:href>/dav/MyApp/images/subdir</D:href>
    <D:propstat>
      <D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
      <D:status>HTTP/1.1 200 OK</D:status>
    </D:propstat>
  </D:response>
  <D:response>
    <D:href>/dav/MyApp/images/a%20%26%20b.png</D:href>
    <D:propstat>
      <D:prop><D:resourcetype/></D:prop>
      <D:status>HTTP/1.1 200 OK</D:status>
    </D:propstat>
  </D:response>
  <D:response>
    <D:href>/dav/MyApp/images/cover&amp;2.jpg</D:href>
    <D:propstat>
      <D:prop><D:resourcetype/></D:prop>
      <D:status>HTTP/1.1 200 OK</D:status>
    </D:propstat>
  </D:response>
  <D:response>
    <D:href>/dav/MyApp/images/gone.jpg</D:href>
    <D:propstat>
      <D:prop><D:resourcetype/></D:prop>
      <D:status>HTTP/1.1 404 Not Found</D:status>
    </D:propstat>
  </D:response>
</D:multistatus>
''';
      final parsed = parsePropfindMultistatus(
        xml,
        collectionPath: '/dav/MyApp/images/',
      );
      expect(parsed, {'a & b.png', 'cover&2.jpg'});

      final client = WebDavClient(
        const WebDAVConfig(
          serverUrl: 'https://dav.test/dav',
          username: 'u',
          password: 'p',
          remotePath: '/MyApp',
        ),
      );
      expect(
        client.buildRequestUri('images/cover #1.png').path,
        '/dav/MyApp/images/cover%20%231.png',
      );
      expect(
        client.buildRequestUri('data.json').toString(),
        'https://dav.test/dav/MyApp/data.json',
      );
    });

    test('P2-14, P2-16, P2-17: config error details, zero-byte image recovery, forceUpload 5xx skip', () async {
      // P2-14: corrupt webdav_config.json vs absent
      final engine = WebDavSyncEngine(
        storage: _MemStorage(dir),
        modules: ModuleRegistry([
          _recordsModule(
            referencedImages: (raw) => const {'cover.png'},
          ),
        ]),
        defaultRemotePath: '/MyApp',
        validateImageHeaders: true,
        clientFactory: (c) => WebDavClient(
          c,
          httpClient: server,
          retryDelay: Duration.zero,
          heartbeatInterval: const Duration(days: 1),
        ),
        clock: () => fixedNow,
      );

      expect((await engine.loadConfigDetailed()).status, ConfigLoadStatus.notFound);
      await File(p.join(dir.path, 'webdav_config.json')).writeAsString('{broken');
      expect((await engine.loadConfigDetailed()).status, ConfigLoadStatus.corrupted);

      // P2-16: zero-byte local image is re-downloaded from valid PNG on remote
      final pngBytes = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2]);
      final data = _encodeItems([_Item('1', 'Show', DateTime.utc(2026, 12, 1))]);
      await File(p.join(dir.path, 'records.json')).writeAsString(data);
      server.seed('/root/MyApp/records.json', data);
      server.seed('/root/MyApp/images/cover.png', pngBytes);
      final imgDir = Directory(p.join(dir.path, 'images'));
      await imgDir.create(recursive: true);
      await File(p.join(imgDir.path, 'cover.png')).writeAsBytes(const []);

      const cfg = WebDAVConfig(
        serverUrl: 'https://dav.test/root',
        username: 'u',
        password: 'p',
        remotePath: '/MyApp',
      );
      final res = await engine.sync(cfg);
      expect(res.success, isTrue, reason: res.error);
      expect(await File(p.join(imgDir.path, 'cover.png')).readAsBytes(), pngBytes);

      // P2-17: forceUpload skips images when PROPFIND returns 500
      server.injectFault(
        (m, path) => m == 'PROPFIND' && path.endsWith('/images/'),
        Faults.serverError(),
      );
      final fu = await engine.forceUpload(cfg);
      expect(fu.success, isTrue);
      expect(fu.warnings, contains(contains('Image sync skipped')));
    });

    test('SecretExchange strict mode rejects unparseable remote and weak ETag updates', () async {
      final store = SecretStore(
        storage: _MemStorage(dir),
        fileName: 'secrets.json',
        namespaces: {'provider'},
      );
      await store.setKey('provider:openai', 'sk-local');

      const cfg = WebDAVConfig(
        serverUrl: 'https://dav.test/root',
        username: 'u',
        password: 'p',
        remotePath: '/MyApp',
      );
      server.seed('/root/MyApp/secrets.json', '{corrupt-secrets');

      final strictEx = SecretExchange(
        store: store,
        rejectUnparseableRemote: true,
        requireStrongEtagOnUpdate: true,
        clientFactory: (c) =>
            WebDavClient(c, httpClient: server, retryDelay: Duration.zero),
      );

      final corruptOutcome = await strictEx.exchange(cfg);
      expect(corruptOutcome.status, SecretExchangeStatus.failed);
      expect(server.readText('/root/MyApp/secrets.json'), '{corrupt-secrets');

      // Now seed valid remote JSON, but emit weak ETag -> strict mode refuses unguarded PUT.
      server.seed(
        '/root/MyApp/secrets.json',
        encodeSecretsDocument(
          SecretsDocument(
            keys: {
              'provider:other': SecretEntry(
                apiKey: 'sk-other',
                updatedAt: DateTime.utc(2026),
              ),
            },
          ),
        ),
      );
      server.interceptor = (req) async {
        if (req.method == 'GET' && req.url.path.endsWith('/secrets.json')) {
          final obj = server.files[req.url.path]!;
          return http.StreamedResponse(
            Stream.value(obj.bytes),
            200,
            headers: {'etag': 'W/"weak-1"'},
          );
        }
        return null;
      };
      final weakOutcome = await strictEx.exchange(cfg);
      expect(weakOutcome.status, SecretExchangeStatus.failed);
      expect(weakOutcome.error, contains('strong ETag'));
    });
  });
}
