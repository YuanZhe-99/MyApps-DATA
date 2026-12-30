/// Purpose: Opt-in transactional storage and synchronization for one application.
/// Inputs: An exclusive local directory and a stable application identifier.
/// Returns: Record, history and publication APIs.
/// Side effects: SQLite and content-addressed files, HTTP only on explicit sync.
/// Notes: No legacy engine or scheduler is started by this library.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';

import '../json/json_preservation.dart';
import '../modules/data_module.dart';
import '../storage/atomic_io.dart';
import '../storage/storage_adapter.dart';
import '../sync/auto_sync_scheduler.dart';
import '../webdav/sync_coordinator.dart';
import '../webdav/sync_journal.dart';
import '../webdav/webdav_client.dart';
import '../webdav/webdav_config.dart';

part 'ledger.dart';
part 'timeline.dart';
part 'transport.dart';
part 'sync.dart';
part 'migration.dart';
part 'module_timeline.dart';
part 'documents.dart';
part 'workspace.dart';
part 'setup.dart';

/// The application supplies both parts. An ID alone is never a conflict key.
typedef ReplicaKey = ({String module, String id});
typedef ReplicaValue = Map<String, Object?>;
typedef ReplicaChanges = Map<ReplicaKey, ReplicaValue?>;
typedef ReplicaSnapshot = ({int revision, Map<ReplicaKey, ReplicaValue> rows});
typedef ReplicaConflict = ({
  ReplicaValue? ancestor,
  ReplicaValue? local,
  ReplicaValue? remote,
});
typedef ReplicaStatus = ({
  int revision,
  int pending,
  int conflicts,
  int remoteRevision,
  String? dataset,
  bool paused,
  bool publishing,
});

const _uuid = Uuid();
const _images = '@images';
const _maxObject = 64 * 1024 * 1024;
final _digestPattern = RegExp(r'^[0-9a-f]{64}$');

/// Purpose: Enforce a flat resource name before any path resolution.
/// Inputs: A legacy image basename.
/// Returns: None.
/// Side effects: Throws on nonportable names.
/// Notes: Reject both Windows and POSIX path separators on every host.
void _checkName(String name) {
  if (name.isEmpty ||
      name == '.' ||
      name == '..' ||
      name.trim() != name ||
      name.endsWith('.') ||
      name.contains(RegExp(r'[\\/:\x00-\x1f]'))) {
    throw const FormatException('Invalid resource name');
  }
}

/// Purpose: Decode a stored, canonical object or tombstone.
/// Inputs: Nullable SQLite text.
/// Returns: A detached JSON value.
/// Side effects: None.
/// Notes: Non-object records are invalid.
ReplicaValue? _decode(Object? raw) =>
    raw == null ? null : jsonDecode(raw as String) as ReplicaValue;

/// Purpose: Validate and serialize a record for comparison and storage.
/// Inputs: Scoped key and value.
/// Returns: Canonical JSON or a deletion.
/// Side effects: None.
/// Notes: The reserved image namespace contains immutable references only.
String? _encode(ReplicaKey key, ReplicaValue? value) {
  if (key.module.trim().isEmpty ||
      key.id.trim().isEmpty ||
      key.module.contains('\u0000') ||
      key.id.contains('\u0000')) {
    throw const FormatException('Invalid record identity');
  }
  if (key.module == _images) {
    _checkName(key.id);
    if (value != null &&
        (value.length != 2 ||
            !_digestPattern.hasMatch(value['sha256'] as String) ||
            (value['bytes'] as int) <= 0 ||
            (value['bytes'] as int) > _maxObject)) {
      throw const FormatException('Invalid image reference');
    }
  }
  return value == null ? null : canonicalJsonEncode(value);
}

/// A single local database. All SQL runs on its owning isolate.
final class Replica {
  /// Purpose: Bind a ready worker to its response channel.
  /// Inputs: Application ID and receive port.
  /// Returns: A local handle.
  /// Side effects: None.
  /// Notes: Use [open] to start the worker.
  Replica._(this.appId, this._responses);

  final String appId;
  final ReceivePort _responses;
  final _pending = <int, Completer<Object?>>{};
  final _commits = StreamController<int>.broadcast();
  late final SendPort _worker;
  int _serial = 0;
  bool _closed = false;
  bool _exclusive = false;

  /// Purpose: Start an exclusive writer in an application-owned directory.
  /// Inputs: Local directory and stable application ID.
  /// Returns: A ready database handle.
  /// Side effects: Creates the database and WAL if needed.
  /// Notes: A closed or failed worker rejects all outstanding calls.
  static Future<Replica> open(
    Directory directory, {
    required String appId,
  }) async {
    _checkName(appId);
    final replies = ReceivePort();
    final result = Replica._(appId, replies);
    final ready = Completer<Replica>();
    replies.listen((message) {
      if (message is SendPort) {
        result._worker = message;
        ready.complete(result);
      } else if (message is (int, Object?, Object?, StackTrace?)) {
        final (id, value, error, stack) = message;
        final response = id == 0 ? ready : result._pending.remove(id)!;
        if (error == null) {
          response.complete(value);
        } else {
          response.completeError(error, stack);
        }
      } else {
        final error = StateError('Replica worker stopped');
        if (!ready.isCompleted) ready.completeError(error);
        for (final request in result._pending.values) {
          request.completeError(error);
        }
        result._pending.clear();
        result._closed = true;
        replies.close();
      }
    });
    try {
      await Isolate.spawn(
        _serve,
        (directory.absolute.path, appId, replies.sendPort),
        onExit: replies.sendPort,
        onError: replies.sendPort,
      );
    } catch (_) {
      replies.close();
      rethrow;
    }
    return ready.future;
  }

  /// Purpose: Dispatch synchronous database operations in message order.
  /// Inputs: Directory, application identity and reply port.
  /// Returns: None.
  /// Side effects: Opens and closes the sole SQLite connection.
  /// Notes: A null command drains and closes the worker.
  static void _serve((String, String, SendPort) args) {
    final (path, app, send) = args;
    late final _Ledger ledger;
    try {
      ledger = _Ledger.open(path, app);
    } catch (error, stack) {
      send.send((0, null, error, stack));
      return;
    }
    final commands = ReceivePort();
    send.send(commands.sendPort);
    commands.listen((message) {
      final (id, operation) = message as (int, Object? Function(_Ledger)?);
      try {
        if (operation == null) {
          commands.close();
          ledger.close();
        }
        send.send((id, operation?.call(ledger), null, null));
      } catch (error, stack) {
        send.send((id, null, error, stack));
      }
    });
  }

  /// Purpose: Queue work with only transferable arguments.
  /// Inputs: A synchronous command, or null to close.
  /// Returns: The command result or its original exception.
  /// Side effects: Sends one isolate message.
  /// Notes: Network and application callbacks stay outside the worker.
  Future<T> _run<T>(T Function(_Ledger)? command) async {
    if (_closed) throw StateError('Replica closed');
    final id = ++_serial;
    final reply = _pending[id] = Completer<Object?>();
    try {
      _worker.send((id, command));
      return await reply.future as T;
    } finally {
      _pending.remove(id);
    }
  }

  /// Purpose: Exclude overlapping remote, migration and restore operations.
  /// Inputs: Operation body.
  /// Returns: Its result.
  /// Side effects: Reserves this handle until completion.
  /// Notes: Local edits can continue during network waits.
  Future<T> _guard<T>(Future<T> Function() operation) async {
    if (_closed || _exclusive) throw StateError('Replica unavailable');
    _exclusive = true;
    try {
      return await operation();
    } finally {
      _exclusive = false;
    }
  }

  /// Purpose: Release the database after previously queued operations.
  /// Inputs: None.
  /// Returns: Completion after the connection closes.
  /// Side effects: Stops the worker.
  /// Notes: Await active sync or restore before closing.
  Future<void> close() async {
    if (_closed) return;
    if (_exclusive) throw StateError('Operation in progress');
    final result = _run<Object?>(null);
    _closed = true;
    await result;
    await _commits.close();
    _responses.close();
  }

  /// Purpose: Read counters without materializing any records.
  /// Inputs: None.
  /// Returns: Durable local and remote progress.
  /// Side effects: None.
  /// Notes: Pending changes survive process termination.
  Future<ReplicaStatus> status() => _run((db) => db.status());

  /// Purpose: Read one record.
  /// Inputs: Scoped identity.
  /// Returns: A detached value or null.
  /// Side effects: None.
  /// Notes: Does not scan the module.
  Future<ReplicaValue?> read(ReplicaKey key) =>
      _run((db) => _decode(db.row(key)?['value']));

  /// Purpose: Read a consistent application or module snapshot.
  /// Inputs: Optional module filter.
  /// Returns: Values and local revision.
  /// Side effects: None.
  /// Notes: Use the revision to reject stale form submissions.
  Future<ReplicaSnapshot> snapshot({String? module}) =>
      _run((db) => db.snapshot(module));

  /// Purpose: Commit related edits together, including explicit deletions.
  /// Inputs: Complete records keyed by module and ID, optional expected revision.
  /// Returns: The resulting local revision.
  /// Side effects: Updates values, history and pending work atomically.
  /// Notes: Null means delete. Unresolved conflicts require [resolve].
  Future<int> commit(ReplicaChanges changes, {int? expectedRevision}) =>
      _edit(changes, expectedRevision, 'local');

  /// Purpose: Return both candidates for all outstanding conflicts.
  /// Inputs: None.
  /// Returns: Scoped conflict values and the review revision.
  /// Side effects: None.
  /// Notes: Null candidates represent deletions.
  Future<({int revision, Map<ReplicaKey, ReplicaConflict> entries})>
  conflicts() => _run((db) => db.conflicts());

  /// Purpose: Apply reviewed conflict resolutions against the observed revision.
  /// Inputs: Explicit choices and the revision presented to the user.
  /// Returns: The new local revision.
  /// Side effects: Stages only results differing from the remote value.
  /// Notes: A stale review never overwrites a newer edit.
  Future<int> resolve(
    ReplicaChanges choices, {
    required int expectedRevision,
  }) => _edit(choices, expectedRevision, 'resolve');

  /// Purpose: Wake automatic sync only for new committed local revisions.
  /// Inputs: Complete changes, optional reviewed revision and origin.
  /// Returns: Current revision.
  /// Side effects: Emits one notification after a durable change.
  /// Notes: A missed notification does not discard pending work.
  Future<int> _edit(
    ReplicaChanges changes,
    int? expected,
    String source,
  ) async {
    final (before, after) = await _run(
      (db) => (db.revision, db.edit(changes, expected, source: source)),
    );
    if (after != before && !_closed) _commits.add(after);
    return after;
  }

  /// Purpose: Stage a verified image before committing its reference.
  /// Inputs: Raw image bytes.
  /// Returns: The value to include in the transaction at [imageKey].
  /// Side effects: Writes a content-addressed object once.
  /// Notes: Uncommitted objects are invisible to other clients.
  Future<ReplicaValue> stageImage(Uint8List bytes) =>
      _run((db) => db.stageImage(bytes));

  /// Purpose: Identify an image reference in a transaction.
  /// Inputs: Flat image name.
  /// Returns: A reserved key.
  /// Side effects: None.
  /// Notes: References are separate from image bytes.
  static ReplicaKey imageKey(String name) => (module: _images, id: name);

  /// Purpose: Retrieve image content by its current name.
  /// Inputs: Image basename.
  /// Returns: Verified bytes or null for a missing reference.
  /// Side effects: Reads the image file.
  /// Notes: Corrupt or missing bytes are reported as errors.
  Future<Uint8List?> readImage(String name) => _run((db) {
    final value = _decode(db.row(imageKey(name))?['value']);
    return value == null ? null : db.image(value);
  });
}
