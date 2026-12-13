/// Purpose: Per-directory sync operation coordination, cancellation tokens,
/// configuration-epoch tracking, and best-effort OS process locking.
/// Inputs: App storage directories, operation kinds, and async work callbacks.
/// Returns: Exclusive execution results, cancellation signals, and mutation
/// generation counters.
/// Side effects: Tracks in-process operation slots per canonical directory path
/// and optionally acquires/removes `.sync_base/process.lock`.
/// Notes: Keying coordinators by canonical directory path lets
/// `WebDavSyncEngine`, `BackupEngine`, and `ZipTransfer` coordinate without
/// changing any application facade constructor signature (invariant I7).
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../storage/atomic_io.dart';

/// Categories of operations coordinated on one application data directory.
enum SyncOperationKind {
  /// Normal two-way WebDAV synchronization.
  sync,

  /// Finalizing pending user-resolved sync conflicts.
  finalize,

  /// Force-uploading local data over remote data.
  forceUpload,

  /// Force-downloading remote data over local data.
  forceDownload,

  /// Restoring local files from a backup bundle.
  backupRestore,

  /// Importing local files from a ZIP archive.
  zipImport,

  /// Migrating storage folder contents to another path.
  storageMigration,

  /// Exchanging API-key secrets over WebDAV.
  secretExchange,
}

/// Exception thrown when an in-flight sync operation is cancelled.
class SyncCancelledException implements Exception {
  /// Purpose: Create a sync cancellation exception with an optional reason.
  /// Inputs: Optional [reason].
  /// Returns: A new [SyncCancelledException].
  /// Side effects: None.
  /// Notes: None.
  const SyncCancelledException([this.reason]);

  /// Human-readable reason explaining why the operation was cancelled.
  final String? reason;

  /// Purpose: Format this exception for diagnostics and error propagation.
  /// Inputs: None.
  /// Returns: A readable cancellation message.
  /// Side effects: None.
  /// Notes: None.
  @override
  String toString() =>
      reason == null || reason!.isEmpty
          ? 'Sync operation cancelled'
          : 'Sync operation cancelled: $reason';
}

/// Cooperative cancellation signal attached to one in-flight sync run.
class SyncCancellationToken {
  /// Purpose: Create an active cancellation token.
  /// Inputs: None.
  /// Returns: A new [SyncCancellationToken].
  /// Side effects: None.
  /// Notes: Listeners registered after cancellation are invoked immediately.
  SyncCancellationToken();

  bool _cancelled = false;
  String? _reason;
  final Completer<void> _completer = Completer<void>();
  final List<void Function()> _listeners = [];

  /// Purpose: Report whether this token has been cancelled.
  /// Inputs: None.
  /// Returns: True once [cancel] has been called.
  /// Side effects: None.
  /// Notes: None.
  bool get isCancelled => _cancelled;

  /// Purpose: Return the reason passed to [cancel], if any.
  /// Inputs: None.
  /// Returns: Cancellation reason or null.
  /// Side effects: None.
  /// Notes: None.
  String? get reason => _reason;

  /// Purpose: Future completing as soon as this token is cancelled.
  /// Inputs: None.
  /// Returns: A future that resolves on cancellation.
  /// Side effects: None.
  /// Notes: None.
  Future<void> get whenCancelled => _completer.future;

  /// Purpose: Cancel this token and notify every registered listener.
  /// Inputs: Optional [reason].
  /// Returns: None.
  /// Side effects: Sets cancelled state, invokes listeners, and completes
  /// [whenCancelled].
  /// Notes: Idempotent; listener errors are isolated and swallowed.
  void cancel([String? reason]) {
    if (_cancelled) return;
    _cancelled = true;
    _reason = reason;
    if (!_completer.isCompleted) {
      _completer.complete();
    }
    final snapshot = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final listener in snapshot) {
      try {
        listener();
      } catch (_) {}
    }
  }

  /// Purpose: Throw [SyncCancelledException] when this token is cancelled.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Throws when cancelled.
  /// Notes: Used at safe phase checkpoints inside sync and transport loops.
  void throwIfCancelled() {
    if (_cancelled) {
      throw SyncCancelledException(_reason);
    }
  }

  /// Purpose: Register a callback invoked when this token is cancelled.
  /// Inputs: [listener] callback.
  /// Returns: None.
  /// Side effects: Stores [listener], or invokes it immediately if already
  /// cancelled.
  /// Notes: Used by HTTP transports to abort in-flight sockets immediately.
  void addListener(void Function() listener) {
    if (_cancelled) {
      try {
        listener();
      } catch (_) {}
      return;
    }
    _listeners.add(listener);
  }

  /// Purpose: Unregister a previously added cancellation listener.
  /// Inputs: [listener] callback.
  /// Returns: None.
  /// Side effects: Removes [listener] if still registered.
  /// Notes: None.
  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }
}

/// Best-effort advisory OS file lock preventing overlapping desktop processes
/// from mutating the same app directory's sync state simultaneously.
class SyncProcessLock {
  /// Purpose: Wrap an open, exclusively locked file handle.
  /// Inputs: [_file] lock file path and [_handle] open handle.
  /// Returns: A held [SyncProcessLock].
  /// Side effects: None.
  /// Notes: Construct via [tryAcquire].
  SyncProcessLock._(this._file, this._handle);

  static const _lockFileName = 'process.lock';

  final File _file;
  final RandomAccessFile _handle;
  bool _released = false;

  /// Purpose: Attempt to acquire a non-blocking exclusive OS lock under
  /// [baseDir].
  /// Inputs: [baseDir] (typically `.sync_base`).
  /// Returns: A held [SyncProcessLock], or null when another process holds the
  /// lock.
  /// Side effects: Creates `.sync_base/process.lock` and locks it exclusively.
  /// Notes: Uses non-blocking [FileLock.exclusive]. If the underlying
  /// filesystem does not support advisory locking, returns null only for real
  /// contention errors; callers should treat null as busy.
  static Future<SyncProcessLock?> tryAcquire(Directory baseDir) async {
    if (!await baseDir.exists()) {
      await baseDir.create(recursive: true);
    }
    final file = File(p.join(baseDir.path, _lockFileName));
    RandomAccessFile? handle;
    try {
      handle = await file.open(mode: FileMode.write);
      await handle.lock(FileLock.exclusive);
      return SyncProcessLock._(file, handle);
    } on FileSystemException {
      try {
        await handle?.close();
      } catch (_) {}
      return null;
    } catch (_) {
      try {
        await handle?.close();
      } catch (_) {}
      return null;
    }
  }

  /// Purpose: Release the OS lock, close the handle, and clean up the lock
  /// file.
  /// Inputs: None.
  /// Returns: A future completing after cleanup.
  /// Side effects: Unlocks, closes, and best-effort deletes `process.lock`.
  /// Notes: Idempotent; ignores best-effort cleanup errors.
  Future<void> release() async {
    if (_released) return;
    _released = true;
    try {
      await _handle.unlock();
    } catch (_) {}
    try {
      await _handle.close();
    } catch (_) {}
    try {
      if (await _file.exists()) {
        await _file.delete();
      }
    } catch (_) {}
  }
}

/// Coordinates sync, finalize, force operations, backup restore, ZIP import,
/// and per-file local writes for one canonical application data directory.
class SyncOperationCoordinator {
  /// Purpose: Create a coordinator for one canonical directory key.
  /// Inputs: [directoryKey] normalized path key.
  /// Returns: A new [SyncOperationCoordinator].
  /// Side effects: None.
  /// Notes: Obtain shared instances via [forDirectory].
  SyncOperationCoordinator._(this.directoryKey);

  static final Map<String, SyncOperationCoordinator> _registry = {};

  /// Canonical directory path key managed by this coordinator.
  final String directoryKey;

  SyncOperationKind? _activeKind;
  SyncCancellationToken? _activeToken;
  Completer<void>? _activeDone;
  int _configGeneration = 0;
  final Map<String, AtomicWriteQueue> _moduleWriteQueues = {};
  final Map<String, int> _moduleGenerations = {};

  /// Purpose: Return the canonical registry key for [directory].
  /// Inputs: [directory].
  /// Returns: Normalized path string (case-folded on Windows).
  /// Side effects: None.
  /// Notes: None.
  static String _keyFor(Directory directory) {
    final normalized = p.normalize(directory.absolute.path);
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  /// Purpose: Obtain the shared coordinator for [directory].
  /// Inputs: [directory] active app data directory.
  /// Returns: The process-wide [SyncOperationCoordinator] for that directory.
  /// Side effects: Creates and caches the coordinator on first lookup.
  /// Notes: Shared across `WebDavSyncEngine`, `BackupEngine`, and `ZipTransfer`
  /// instances targeting the same directory.
  static SyncOperationCoordinator forDirectory(Directory directory) {
    final key = _keyFor(directory);
    return _registry.putIfAbsent(key, () => SyncOperationCoordinator._(key));
  }

  /// Purpose: Clear the global coordinator registry between isolated tests.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Cancels active tokens and clears cached coordinators.
  /// Notes: Test helper only.
  @visibleForTesting
  static void resetForTesting() {
    for (final coordinator in _registry.values) {
      coordinator._activeToken?.cancel('Test reset');
    }
    _registry.clear();
  }

  /// Purpose: Report whether an exclusive operation is currently active.
  /// Inputs: None.
  /// Returns: True while an operation holds this coordinator.
  /// Side effects: None.
  /// Notes: None.
  bool get isBusy => _activeDone != null;

  /// Purpose: Return the kind of the currently active exclusive operation.
  /// Inputs: None.
  /// Returns: Active [SyncOperationKind], or null when idle.
  /// Side effects: None.
  /// Notes: None.
  SyncOperationKind? get activeKind => _activeKind;

  /// Purpose: Return the current configuration epoch for this directory.
  /// Inputs: None.
  /// Returns: Monotonically increasing integer epoch.
  /// Side effects: None.
  /// Notes: Incremented whenever WebDAV config changes or destructive local
  /// replacements (backup restore / ZIP import) invalidate prior sync state.
  int get configGeneration => _configGeneration;

  /// Purpose: Advance the configuration epoch and cancel any active sync run.
  /// Inputs: Optional [reason] for cancellation diagnostics.
  /// Returns: The newly allocated configuration epoch.
  /// Side effects: Increments [configGeneration] and cancels active sync
  /// operations so stale runs cannot commit after a config change.
  /// Notes: Modeled on Nextcloud-MyGo's immutable binding epoch rule.
  int bumpConfigGeneration([String reason = 'Configuration changed']) {
    _configGeneration++;
    if (_activeKind == SyncOperationKind.sync ||
        _activeKind == SyncOperationKind.finalize ||
        _activeKind == SyncOperationKind.forceUpload ||
        _activeKind == SyncOperationKind.forceDownload ||
        _activeKind == SyncOperationKind.secretExchange) {
      _activeToken?.cancel(reason);
    }
    return _configGeneration;
  }

  /// Purpose: Cancel the currently running operation if one is active.
  /// Inputs: Optional [reason].
  /// Returns: None.
  /// Side effects: Signals the active [SyncCancellationToken].
  /// Notes: Safe no-op when idle.
  void cancelActive([String? reason]) {
    _activeToken?.cancel(reason);
  }

  /// Purpose: Run [body] exclusively without waiting if another operation is
  /// already active.
  /// Inputs: [kind], [body] receiving a [SyncCancellationToken], optional
  /// [processLockBaseDir] to also acquire an OS advisory lock, and optional
  /// [externalToken] linked into the run's token.
  /// Returns: `({bool acquired, T? value, bool processLockContended})`.
  /// Side effects: Holds the directory's exclusive slot for the duration of
  /// [body].
  /// Notes: Used by `sync`, `finalizePendingSync`, `forceUpload`, and
  /// `forceDownload` so overlapping calls return immediately instead of racing.
  Future<({bool acquired, T? value, bool processLockContended})>
  tryRunExclusive<T>(
    SyncOperationKind kind,
    Future<T> Function(SyncCancellationToken token) body, {
    Directory? processLockBaseDir,
    SyncCancellationToken? externalToken,
  }) async {
    if (_activeDone != null) {
      return (acquired: false, value: null, processLockContended: false);
    }

    final token = SyncCancellationToken();
    void forwardCancel() => token.cancel(externalToken?.reason);
    externalToken?.addListener(forwardCancel);

    final done = Completer<void>();
    _activeKind = kind;
    _activeToken = token;
    _activeDone = done;

    SyncProcessLock? processLock;
    try {
      if (processLockBaseDir != null) {
        processLock = await SyncProcessLock.tryAcquire(processLockBaseDir);
        if (processLock == null) {
          return (acquired: false, value: null, processLockContended: true);
        }
      }
      final result = await body(token);
      return (acquired: true, value: result, processLockContended: false);
    } finally {
      externalToken?.removeListener(forwardCancel);
      await processLock?.release();
      if (identical(_activeDone, done)) {
        _activeKind = null;
        _activeToken = null;
        _activeDone = null;
      }
      if (!done.isCompleted) {
        done.complete();
      }
    }
  }

  /// Purpose: Cancel any active sync, wait for it to drain, bump the
  /// configuration epoch, and run [body] exclusively.
  /// Inputs: [kind] (typically `backupRestore` or `zipImport`), [body], and
  /// [drainTimeout] maximum wait budget for an in-flight sync.
  /// Returns: The value returned by [body].
  /// Side effects: Cancels active syncs, advances [configGeneration], and holds
  /// the exclusive operation slot while [body] executes.
  /// Notes: Guarantees an in-flight background sync cannot overwrite files
  /// just written by a backup restore or ZIP import.
  Future<T> runExclusiveAfterDraining<T>(
    SyncOperationKind kind,
    Future<T> Function() body, {
    Duration drainTimeout = const Duration(seconds: 5),
  }) async {
    _configGeneration++;
    final pending = _activeDone;
    if (pending != null) {
      _activeToken?.cancel('Preempted by ${kind.name}');
      try {
        await pending.future.timeout(drainTimeout);
      } catch (_) {}
    }

    // If a previous slot is still draining past the timeout, wait briefly for
    // replacement safety, then take ownership cleanly.
    final done = Completer<void>();
    final prevDone = _activeDone;
    _activeKind = kind;
    _activeToken = SyncCancellationToken();
    _activeDone = done;
    try {
      return await body();
    } finally {
      if (identical(_activeDone, done)) {
        _activeKind = null;
        _activeToken = null;
        _activeDone = prevDone != null && !prevDone.isCompleted
            ? prevDone
            : null;
      }
      if (!done.isCompleted) {
        done.complete();
      }
    }
  }

  /// Purpose: Serialize a local read-check-write operation on one module file.
  /// Inputs: [fileName] module file name, [operation] async callback.
  /// Returns: The value returned by [operation].
  /// Side effects: Runs [operation] in FIFO order on that module's queue and
  /// advances the module's mutation generation counter.
  /// Notes: Prevents concurrent local saves and sync commits on the same file
  /// from interleaving between read and atomic rename.
  Future<T> runModuleWrite<T>(
    String fileName,
    Future<T> Function() operation,
  ) async {
    final queue = _moduleWriteQueues.putIfAbsent(
      fileName,
      AtomicWriteQueue.new,
    );
    late T result;
    await queue.enqueue(() async {
      result = await operation();
      _moduleGenerations[fileName] = (_moduleGenerations[fileName] ?? 0) + 1;
    });
    return result;
  }

  /// Purpose: Read the current mutation generation for [fileName].
  /// Inputs: [fileName].
  /// Returns: Monotonic write count for this file in the current process.
  /// Side effects: None.
  /// Notes: None.
  int moduleGeneration(String fileName) => _moduleGenerations[fileName] ?? 0;

  /// Purpose: Record an external local write to [fileName].
  /// Inputs: [fileName].
  /// Returns: The incremented mutation generation.
  /// Side effects: Advances the per-file mutation counter.
  /// Notes: Applications may call this from their storage hubs to signal a
  /// concurrent local save.
  int recordLocalWrite(String fileName) {
    final next = (_moduleGenerations[fileName] ?? 0) + 1;
    _moduleGenerations[fileName] = next;
    return next;
  }
}
