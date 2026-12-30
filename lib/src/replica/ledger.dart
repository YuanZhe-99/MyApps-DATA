part of 'replica.dart';

typedef _Rows = Map<ReplicaKey, String?>;

/// Purpose: Read a checked, bounded file without following a leaf symlink.
/// Inputs: File and expected digest.
/// Returns: Original bytes.
/// Side effects: Reads disk.
/// Notes: Untrusted digests never become arbitrary paths.
Uint8List _verified(File file, String hash) {
  if (!_digestPattern.hasMatch(hash) ||
      FileSystemEntity.typeSync(file.path, followLinks: false) !=
          FileSystemEntityType.file ||
      file.lengthSync() > _maxObject) {
    throw const FormatException('Missing or invalid object');
  }
  final bytes = file.readAsBytesSync();
  if (sha256BytesHex(bytes) != hash) {
    throw const FormatException('Object checksum mismatch');
  }
  return bytes;
}

/// Purpose: Publish a new immutable file after flushing the complete content.
/// Inputs: Destination and bytes.
/// Returns: None.
/// Side effects: Creates directories and replaces a uniquely named temporary file.
/// Notes: Existing objects must match exactly.
void _publish(File file, List<int> bytes) {
  if (bytes.length > _maxObject) {
    throw const FormatException('Object too large');
  }
  if (file.existsSync()) {
    _verified(file, sha256BytesHex(bytes));
    return;
  }
  file.parent.createSync(recursive: true);
  final temp = File('${file.path}.${_uuid.v4()}.tmp');
  try {
    temp.writeAsBytesSync(bytes, flush: true);
    temp.renameSync(file.path);
  } finally {
    if (temp.existsSync()) temp.deleteSync();
  }
}

/// Purpose: Recover the identity used by a SQLite result row.
/// Inputs: Row containing module and id.
/// Returns: A scoped key.
/// Side effects: None.
/// Notes: JSON array indices are never used for identity.
ReplicaKey _key(Row row) =>
    (module: row['module'] as String, id: row['id'] as String);

/// Isolate-private database and local object store.
final class _Ledger {
  /// Purpose: Retain exclusive resources.
  /// Inputs: Root path, app identity, connection and process lock.
  /// Returns: An open ledger.
  /// Side effects: None.
  /// Notes: Only the worker can access these objects.
  _Ledger(this.path, this.app, this.db, this.lock);

  final String path;
  final String app;
  final Database db;
  final RandomAccessFile lock;
  ReplicaMigration? codec;

  /// Purpose: Open a local WAL database and reject foreign or newer formats.
  /// Inputs: Dedicated root and application identity.
  /// Returns: The initialized ledger.
  /// Side effects: Initializes schema and exclusive writer lock.
  /// Notes: No in-place conversion of old files.
  factory _Ledger.open(String path, String app) {
    if (path.startsWith(r'\\')) {
      throw ArgumentError('A local filesystem is required');
    }
    Directory(path).createSync(recursive: true);
    final lock = File(
      p.join(path, 'writer.lock'),
    ).openSync(mode: FileMode.append);
    Database? connection;
    try {
      lock.lockSync(FileLock.exclusive);
      final db = connection = sqlite3.open(p.join(path, 'replica.sqlite'));
      final ledger = _Ledger(path, app, db, lock);
      // POSIX advisory locks can be shared by isolates of the same process.
      // The database must independently exclude a second writer handle.
      db.execute('PRAGMA locking_mode=EXCLUSIVE');
      if (db.userVersion > 1) throw StateError('Unsupported local schema');
      if (db.select('PRAGMA journal_mode=WAL').single.values.first != 'wal') {
        throw StateError('WAL unavailable');
      }
      db.execute(
        'PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON; PRAGMA busy_timeout=3000;',
      );
      if (db.userVersion == 0) {
        ledger.transaction(() {
          db.execute('''
            CREATE TABLE meta(name TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT;
            CREATE TABLE revisions(rev INTEGER PRIMARY KEY, created TEXT NOT NULL, source TEXT NOT NULL) STRICT;
            CREATE TABLE items(
              module TEXT NOT NULL, id TEXT NOT NULL, value TEXT, base TEXT,
              conflict INTEGER NOT NULL, ancestor TEXT,
              dirty INTEGER GENERATED ALWAYS AS (value IS NOT base) STORED,
              PRIMARY KEY(module,id)) STRICT;
            CREATE INDEX pending ON items(dirty) WHERE dirty=1;
            CREATE INDEX conflicts ON items(conflict) WHERE conflict=1;
            CREATE TABLE changes(rev INTEGER REFERENCES revisions, module TEXT NOT NULL,
              id TEXT NOT NULL, value TEXT, PRIMARY KEY(rev,module,id)) STRICT;
            CREATE TABLE outgoing(singleton INTEGER PRIMARY KEY CHECK(singleton=1),
              header TEXT NOT NULL, payload BLOB NOT NULL) STRICT;
            PRAGMA user_version=1;
          ''');
          ledger.set('app', app);
          ledger.set('writer', _uuid.v4());
        });
      }
      if (ledger.get('app') != app || ledger.get('writer') == null) {
        throw StateError('Wrong application or incomplete replica');
      }
      return ledger;
    } catch (_) {
      connection?.close();
      lock.closeSync();
      rethrow;
    }
  }

  /// Purpose: Drain and release storage ownership.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Closes SQLite and the file lock.
  /// Notes: Called once per worker.
  void close() {
    try {
      db.close();
    } finally {
      lock.closeSync();
    }
  }

  /// Purpose: Enforce atomic commits without asynchronous gaps.
  /// Inputs: Synchronous work.
  /// Returns: Committed result.
  /// Side effects: Commits or rolls back one immediate transaction.
  /// Notes: No network calls inside this boundary.
  T transaction<T>(T Function() body) {
    db.execute('BEGIN IMMEDIATE');
    try {
      final result = body();
      db.execute('COMMIT');
      return result;
    } catch (_) {
      if (!db.autocommit) db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Purpose: Read one internal setting.
  /// Inputs: Name.
  /// Returns: Current value or null.
  /// Side effects: None.
  /// Notes: No credentials are stored.
  String? get(String name) =>
      db.select('SELECT value FROM meta WHERE name=?', [
            name,
          ]).firstOrNull?['value']
          as String?;

  /// Purpose: Store one internal setting.
  /// Inputs: Name and value.
  /// Returns: None.
  /// Side effects: Upserts the value.
  /// Notes: Called as part of a transaction for grouped settings.
  void set(String name, String value) =>
      db.execute('INSERT OR REPLACE INTO meta VALUES(?,?)', [name, value]);

  /// Purpose: Read the latest local revision.
  /// Inputs: None.
  /// Returns: Zero for an empty database.
  /// Side effects: None.
  /// Notes: Revisions include conflict transitions.
  int get revision =>
      db
              .select('SELECT coalesce(max(rev),0) FROM revisions')
              .single
              .values
              .first
          as int;

  /// Purpose: Query a single row including the remote shadow.
  /// Inputs: Scoped identity.
  /// Returns: Matching row or null.
  /// Side effects: None.
  /// Notes: Tombstones remain distinguishable from absent rows.
  Row? row(ReplicaKey key) => db.select(
    'SELECT * FROM items WHERE module=? AND id=?',
    [key.module, key.id],
  ).firstOrNull;

  /// Purpose: Summarize durable work and remote progress.
  /// Inputs: None.
  /// Returns: Indexed counters and binding state.
  /// Side effects: None.
  /// Notes: No scans of record values.
  ReplicaStatus status() => (
    revision: revision,
    pending:
        db
                .select('SELECT count(*) FROM items WHERE dirty=1')
                .single
                .values
                .first
            as int,
    conflicts:
        db
                .select('SELECT count(*) FROM items WHERE conflict=1')
                .single
                .values
                .first
            as int,
    remoteRevision: int.parse(get('remoteRev') ?? '0'),
    dataset: get('dataset'),
    paused: get('paused') == '1',
    publishing: db.select('SELECT 1 FROM outgoing').isNotEmpty,
  );

  /// Purpose: Read a stable snapshot on the sole writer.
  /// Inputs: Optional module.
  /// Returns: Current non-deleted values.
  /// Side effects: None.
  /// Notes: Excludes all internal metadata.
  ReplicaSnapshot snapshot(String? module) {
    final rows = db.select(
      'SELECT module,id,value FROM items WHERE value IS NOT NULL ${module == null ? '' : 'AND module=?'}',
      [?module],
    );
    return (
      revision: revision,
      rows: {for (final row in rows) _key(row): _decode(row['value'])!},
    );
  }

  /// Purpose: Capture review candidates without choosing a winner.
  /// Inputs: None.
  /// Returns: Current revision and all conflicts.
  /// Side effects: None.
  /// Notes: The ancestor is retained across subsequent remote edits.
  ({int revision, Map<ReplicaKey, ReplicaConflict> entries}) conflicts() => (
    revision: revision,
    entries: {
      for (final row in db.select('SELECT * FROM items WHERE conflict=1'))
        _key(row): (
          local: _decode(row['value']),
          remote: _decode(row['base']),
          ancestor: _decode(row['ancestor']),
        ),
    },
  );

  /// Purpose: Add one revision and its changed keys.
  /// Inputs: Origin and canonical after-images.
  /// Returns: Current revision, unchanged on no-op.
  /// Side effects: Appends history within the caller's transaction.
  /// Notes: The changes table never includes endpoint state.
  int record(String source, _Rows changes) {
    if (changes.isEmpty) return revision;
    db.execute('INSERT INTO revisions(created,source) VALUES(?,?)', [
      DateTime.now().toUtc().toIso8601String(),
      source,
    ]);
    final rev = db.lastInsertRowId;
    final add = db.prepare('INSERT INTO changes VALUES(?,?,?,?)');
    try {
      for (final entry in changes.entries) {
        add.execute([rev, entry.key.module, entry.key.id, entry.value]);
      }
    } finally {
      add.close();
    }
    return rev;
  }

  /// Purpose: Commit a local edit or explicit resolution.
  /// Inputs: Record values, expected revision and source.
  /// Returns: New revision or previous on semantic no-op.
  /// Side effects: Updates current rows, pending index and history atomically.
  /// Notes: Only resolution may change a conflicted record.
  int edit(ReplicaChanges changes, int? expected, {String source = 'local'}) =>
      transaction(() {
        if (expected != null && expected != revision) {
          throw StateError('Stale revision');
        }
        final delta = <ReplicaKey, String?>{};
        for (final entry in changes.entries) {
          final key = entry.key;
          final prior = row(key);
          final raw = _encode(key, entry.value);
          final conflict = prior?['conflict'] == 1;
          if (!conflict && source == 'resolve') {
            throw StateError('Review required');
          }
          if (!conflict && prior?['value'] == raw) continue;
          if (conflict && source != 'resolve' && source != 'review') {
            if (prior?['value'] == raw) continue;
            throw StateError('Review required');
          }
          if (key.module == _images && raw != null) image(entry.value!);
          db.execute(
            '''INSERT INTO items(module,id,value,conflict) VALUES(?,?,?,0)
          ON CONFLICT(module,id) DO UPDATE SET value=excluded.value,conflict=0,ancestor=NULL''',
            [key.module, key.id, raw],
          );
          delta[key] = raw;
        }
        if (source == 'restore') set('paused', '1');
        return record(source, delta);
      });

  /// Purpose: Stage an immutable image outside the SQL transaction.
  /// Inputs: Nonempty bounded content.
  /// Returns: Hash and length reference.
  /// Side effects: Writes new content once.
  /// Notes: A crash before SQL commit can only leave an orphan.
  ReplicaValue stageImage(Uint8List bytes) {
    if (bytes.isEmpty || bytes.length > _maxObject) {
      throw const FormatException('Invalid image size');
    }
    final hash = sha256BytesHex(bytes);
    _publish(File(p.join(path, 'blobs', hash)), bytes);
    return {'sha256': hash, 'bytes': bytes.length};
  }

  /// Purpose: Verify a resource before it is referenced or returned.
  /// Inputs: Image metadata.
  /// Returns: Verified bytes.
  /// Side effects: Reads local content.
  /// Notes: A missing object is never treated as an empty image.
  Uint8List image(ReplicaValue value) {
    final hash = value['sha256'] as String;
    final bytes = _verified(File(p.join(path, 'blobs', hash)), hash);
    if (bytes.length != value['bytes']) {
      throw const FormatException('Image size mismatch');
    }
    return bytes;
  }
}
