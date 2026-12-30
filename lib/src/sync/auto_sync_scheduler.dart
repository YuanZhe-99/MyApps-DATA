/// Purpose: Generic auto-sync scheduler core hardened with dirty-generation
/// tracking, bounded maximum debounce wait, persistent dirty/health state,
/// lifecycle & graceful drain handling, stop/epoch cancellation, task-level
/// error backoff, network-recovery triggers, and listener exception isolation.
/// Inputs: Application hooks (`isAutoSyncActive`, `runSync`,
/// `consumeLocalDataChanged`, optional `onPeriodicTick`, `onResume`,
/// `onCancelSync`, `storage`, `connectivityStream`).
/// Returns: Sync status, health state, reload notifications, and status-change
/// notifications.
/// Side effects: Registers with `WidgetsBinding`, owns debounce/periodic/retry
/// timers, persists optional `.sync_base/sync_state.json` dirty metadata, and
/// invokes app-supplied callbacks.
/// Notes: Preserves the existing `AutoSyncScheduler` public API so all app
/// facades and tests work unmodified (invariant I7).
library;

import 'dart:async';
import 'dart:math';

import 'package:flutter/widgets.dart';

import '../storage/storage_adapter.dart';
import '../webdav/sync_journal.dart';
import '../webdav/webdav_client.dart';

/// Outcome of one sync attempt handed back to [AutoSyncScheduler].
class AutoSyncResult {
  /// Purpose: Create an auto-sync result.
  /// Inputs: [success], [hasConflicts] (default false), optional [error],
  /// [errorCategory], [retryAfter], [warnings], and [hasUncertainWrites].
  /// Returns: A new [AutoSyncResult].
  /// Side effects: None.
  /// Notes: Backward-compatible with existing 1–3 argument call sites.
  const AutoSyncResult({
    required this.success,
    this.hasConflicts = false,
    this.error,
    this.errorCategory = SyncErrorCategory.none,
    this.retryAfter,
    this.warnings = const [],
    this.hasUncertainWrites = false,
  });

  /// Whether the underlying sync finished without a fatal or per-file error.
  final bool success;

  /// Whether unresolved conflicts were found (triggers a conflict status).
  final bool hasConflicts;

  /// Error text when [success] is false or when conflicts carry detail.
  final String? error;

  /// Classified error category for task-level retry/backoff decisions.
  final SyncErrorCategory errorCategory;

  /// Optional server-requested retry delay (e.g. from HTTP `Retry-After`).
  final Duration? retryAfter;

  /// Non-fatal warnings such as individual image transfer failures.
  final List<String> warnings;

  /// Whether an upload ended with an uncertain remote write outcome.
  final bool hasUncertainWrites;

  /// Purpose: Report whether data synced cleanly while warnings remain.
  /// Inputs: None.
  /// Returns: True when [success] is true, [!hasConflicts], and [warnings] is
  /// non-empty.
  /// Side effects: None.
  /// Notes: None.
  bool get isPartialSuccess => success && !hasConflicts && warnings.isNotEmpty;
}

/// Purpose: Return whether auto-sync is configured and enabled.
/// Inputs: None.
/// Returns: `Future<bool>` — true when a background sync may proceed.
/// Side effects: Typically reads persisted WebDAV config.
/// Notes: Checked on every trigger; inactive configs skip silently.
typedef AutoSyncPredicate = Future<bool> Function();

/// Purpose: Execute one auto-sync attempt and report its outcome.
/// Inputs: None.
/// Returns: `Future<AutoSyncResult>`.
/// Side effects: Performs network and local storage I/O via the app's sync
/// service.
/// Notes: Must pass `autoResolve: false` (invariant I4).
typedef AutoSyncRunSync = Future<AutoSyncResult> Function();

/// Purpose: Consume the engine's sticky local-data-changed flag.
/// Inputs: None.
/// Returns: True if local files or images changed since the last consume.
/// Side effects: Resets the flag.
/// Notes: Drives UI reload fan-out after background or manual syncs.
typedef AutoSyncConsumeLocalDataChanged = bool Function();

/// Purpose: Run an app-specific periodic or resume side effect.
/// Inputs: None.
/// Returns: `FutureOr<void>`.
/// Side effects: App-defined (daily backup check, reminder refresh, etc.).
/// Notes: Errors thrown by hooks are caught and swallowed so a failing side
/// effect never disrupts the sync scheduler.
typedef AutoSyncSideEffect = FutureOr<void> Function();

/// Generic auto-sync scheduler shared by all consumer apps.
class AutoSyncScheduler with WidgetsBindingObserver {
  /// Purpose: Create an auto-sync scheduler.
  /// Inputs: Required [isAutoSyncActive] and [runSync]; optional
  /// [consumeLocalDataChanged], [onPeriodicTick], [onResume], [onCancelSync],
  /// [storage], [journalStore], [connectivityStream], [localChanges], [minimumInterval], timing knobs
  /// ([debounceDuration], [maxDebounceWait], [periodicInterval],
  /// [connectivityDebounce], [retryBackoffSteps]), [enableRetryBackoff],
  /// [flushOnBackground], [random], and [clock].
  /// Returns: A new [AutoSyncScheduler].
  /// Side effects: None until [start] is called.
  /// Notes: Defaults preserve the 30s debounce and 15m periodic timer while
  /// adding a 3-minute max debounce ceiling, dirty-generation tracking, and
  /// exponential task-level retry backoff.
  AutoSyncScheduler({
    required this.isAutoSyncActive,
    required this.runSync,
    this.consumeLocalDataChanged,
    this.onPeriodicTick,
    this.onResume,
    this.onCancelSync,
    this.storage,
    this.journalStore = const SyncJournalStore(),
    this.connectivityStream,
    this.localChanges,
    this.minimumInterval = Duration.zero,
    this.debounceDuration = const Duration(seconds: 30),
    this.maxDebounceWait = const Duration(minutes: 3),
    this.periodicInterval = const Duration(minutes: 15),
    this.connectivityDebounce = const Duration(seconds: 2),
    this.retryBackoffSteps = _defaultRetryBackoffSteps,
    this.enableRetryBackoff = true,
    this.flushOnBackground = false,
    Random? random,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now,
       _random = random;

  static const List<Duration> _defaultRetryBackoffSteps = [
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(minutes: 1),
    Duration(minutes: 5),
    Duration(minutes: 15),
  ];

  /// Trailing-edge debounce delay after a storage save (default 30s).
  final Duration debounceDuration;

  /// Upper bound on how long continuous saves may defer a sync (default 3m).
  /// Set to null to disable the ceiling.
  final Duration? maxDebounceWait;

  /// Interval of the keep-alive periodic timer (default 15m).
  final Duration periodicInterval;

  /// Debounce applied to rapid connectivity restoration flaps (default 2s).
  final Duration connectivityDebounce;

  /// Escalating delays used for retryable sync failures.
  final List<Duration> retryBackoffSteps;

  /// Whether transient sync failures schedule an automatic backoff retry.
  final bool enableRetryBackoff;

  /// Whether `paused`/`hidden` lifecycle transitions trigger a best-effort
  /// background sync when unsynced local changes exist.
  final bool flushOnBackground;

  /// Predicate deciding whether auto-sync should run right now.
  final AutoSyncPredicate isAutoSyncActive;

  /// Callback running one background sync attempt.
  final AutoSyncRunSync runSync;

  /// Optional sticky-flag consumer driving UI reloads.
  final AutoSyncConsumeLocalDataChanged? consumeLocalDataChanged;

  /// Optional hook run alongside the periodic timer.
  final AutoSyncSideEffect? onPeriodicTick;

  /// Optional hook run alongside `AppLifecycleState.resumed`.
  final AutoSyncSideEffect? onResume;

  /// Optional hook invoked on [stop] to cancel an in-flight engine run.
  final void Function()? onCancelSync;

  /// Optional storage adapter enabling persistent dirty/health state across
  /// app restarts.
  final StorageAdapter? storage;

  /// Journal/state store used when [storage] is supplied.
  final SyncJournalStore journalStore;

  /// Optional connectivity stream emitting `true` when network returns.
  final Stream<bool>? connectivityStream;

  /// Local commit notifications. Remote imports never enter this stream.
  final Stream<int>? localChanges;

  /// Minimum interval between automatic network attempts, including resume.
  final Duration minimumInterval;
  StreamSubscription<int>? _saveSub;
  DateTime? _lastAttempt;
  DateTime? _serverDeadline;
  Timer? _cooldown;

  final DateTime Function() _clock;
  final Random? _random;

  Timer? _debounce;
  Timer? _periodic;
  Timer? _retryTimer;
  Timer? _connectivityTimer;
  StreamSubscription<bool>? _connectivitySub;

  bool _syncing = false;
  Future<void>? _hydrating;
  bool _started = false;
  int _runEpoch = 0;
  int _dirtyGeneration = 0;
  int _completedGeneration = 0;
  DateTime? _firstDirtyAt;
  int _consecutiveRetryableFailures = 0;
  Completer<void>? _activeSyncDone;

  DateTime? _lastSuccessAt;
  DateTime? _lastConnectedAt;
  DateTime? _lastDataSyncAt;
  DateTime? _lastImageSyncAt;
  DateTime? _lastFailureAt;
  DateTime? _nextRetryAt;
  String? _lastError;
  SyncErrorCategory _lastErrorCategory = SyncErrorCategory.none;
  List<String> _lastWarnings = const [];
  bool _hasPendingConflicts = false;
  bool _hasUnresolvedPersistedConflicts = false;
  bool _hasUncertainWrites = false;
  SyncHealthState _healthState = SyncHealthState.idle;

  final List<void Function()> _onLocalDataChanged = [];
  final List<void Function()> _onStatusChanged = [];

  /// Timestamp of the most recent successful sync.
  DateTime? get lastSuccessAt => _lastSuccessAt;

  /// Timestamp of the most recent successful remote contact.
  DateTime? get lastConnectedAt => _lastConnectedAt;

  /// Timestamp of the most recent complete data-module sync.
  DateTime? get lastDataSyncAt => _lastDataSyncAt;

  /// Timestamp of the most recent warning-free image sync.
  DateTime? get lastImageSyncAt => _lastImageSyncAt;

  /// Timestamp of the most recent sync failure or conflict detection.
  DateTime? get lastFailureAt => _lastFailureAt;

  /// Scheduled timestamp for the next automatic retry, if any.
  DateTime? get nextRetryAt => _nextRetryAt;

  /// Most recent error message; null after a successful sync.
  String? get lastError => _lastError;

  /// Machine-readable category of the most recent failure.
  SyncErrorCategory get lastErrorCategory => _lastErrorCategory;

  /// Non-fatal warnings from the most recent sync attempt.
  List<String> get lastWarnings => _lastWarnings;

  /// Whether the most recent result reported conflicts awaiting manual action.
  bool get hasPendingConflicts => _hasPendingConflicts;

  /// Whether unresolved conflicts remain persisted even if a later transient
  /// network failure occurred.
  bool get hasUnresolvedPersistedConflicts => _hasUnresolvedPersistedConflicts;

  /// Whether the most recent sync succeeded for data with remaining warnings.
  bool get hasPartialWarnings =>
      _lastError == null && !_hasPendingConflicts && _lastWarnings.isNotEmpty;

  /// Whether local saves occurred that have not yet been confirmed synced.
  bool get hasPendingLocalChanges => _dirtyGeneration > _completedGeneration;

  /// Purpose: Expose an outstanding remote acknowledgement to status views.
  /// Inputs: None.
  /// Returns: True until the engine reconciles an uncertain write.
  /// Side effects: None.
  /// Notes: Independent of the last successful sync timestamp.
  bool get hasUncertainWrites => _hasUncertainWrites;

  /// Current dirty generation counter (incremented on local saves).
  int get dirtyGeneration => _dirtyGeneration;

  /// Highest dirty generation confirmed synchronized.
  int get completedGeneration => _completedGeneration;

  /// High-level sync health state.
  SyncHealthState get healthState => _healthState;

  /// Whether a sync attempt is currently running.
  bool get isSyncing => _syncing;

  /// Purpose: Register a UI reload callback.
  /// Inputs: [callback].
  /// Returns: None.
  /// Side effects: Appends [callback] to the reload listener list.
  /// Notes: Pair with [removeOnLocalDataChanged] in `dispose`.
  void addOnLocalDataChanged(void Function() callback) =>
      _onLocalDataChanged.add(callback);

  /// Purpose: Unregister a UI reload callback.
  /// Inputs: [callback].
  /// Returns: None.
  /// Side effects: Removes [callback] from the reload listener list.
  /// Notes: None.
  void removeOnLocalDataChanged(void Function() callback) =>
      _onLocalDataChanged.remove(callback);

  /// Purpose: Register a status-change callback.
  /// Inputs: [callback].
  /// Returns: None.
  /// Side effects: Appends [callback] to the status listener list.
  /// Notes: Pair with [removeOnStatusChanged] in `dispose`.
  void addOnStatusChanged(void Function() callback) =>
      _onStatusChanged.add(callback);

  /// Purpose: Unregister a status-change callback.
  /// Inputs: [callback].
  /// Returns: None.
  /// Side effects: Removes [callback] from the status listener list.
  /// Notes: None.
  void removeOnStatusChanged(void Function() callback) =>
      _onStatusChanged.remove(callback);

  /// Purpose: Restore persisted dirty-generation and sync-health state from
  /// `.sync_base/sync_state.json` when [storage] is configured.
  /// Inputs: None.
  /// Returns: A future completing once persisted state has been loaded.
  /// Side effects: Hydrates dirty counters, timestamps, and conflict awareness.
  /// Notes: Automatically called on [start] when [storage] is provided.
  Future<void> restorePersistedState() async {
    final adapter = storage;
    if (adapter == null) return;
    final initialGeneration = _dirtyGeneration;
    final epoch = _runEpoch;
    try {
      final appDir = await adapter.getAppDir();
      final state = await journalStore.readState(appDir);
      final persistedConflicts = await journalStore.readPendingConflicts(
        appDir,
      );
      if (epoch != _runEpoch) return;
      if (state.dirtyGeneration > initialGeneration) {
        _dirtyGeneration += state.dirtyGeneration - initialGeneration;
      }
      if (state.completedGeneration > _completedGeneration) {
        _completedGeneration = state.completedGeneration;
      }
      _lastConnectedAt ??= state.lastConnectedAt;
      _lastDataSyncAt ??= state.lastDataSyncAt;
      _lastImageSyncAt ??= state.lastImageSyncAt;
      _lastSuccessAt ??= state.lastDataSyncAt;
      _lastFailureAt ??= state.lastFailureAt;
      if (state.nextRetryAt?.isAfter(_clock()) ?? false) {
        _nextRetryAt = _serverDeadline = state.nextRetryAt;
      }
      _lastError ??= state.lastError;
      if (_lastErrorCategory == SyncErrorCategory.none) {
        _lastErrorCategory = state.lastErrorCategory;
      }
      _hasUncertainWrites = state.hasUncertainWrites;
      if (state.hasPendingConflicts || persistedConflicts.isNotEmpty) {
        _hasPendingConflicts = true;
        _hasUnresolvedPersistedConflicts = true;
      }
      if (_healthState == SyncHealthState.idle) {
        _healthState = hasPendingLocalChanges
            ? SyncHealthState.pendingChanges
            : state.healthState;
      }
      _notifyStatusChanged();
    } catch (_) {}
  }

  /// Purpose: Record a manual sync result through the same status path.
  /// Inputs: [result].
  /// Returns: None.
  /// Side effects: Updates status fields, resets/adjusts backoff, persists
  /// state, and notifies status listeners.
  /// Notes: Manual sync pages call this so banners clear after manual success.
  void recordSyncResult(AutoSyncResult result) {
    _applyResult(result, runGeneration: _dirtyGeneration, scheduleRetry: false);
  }

  /// Purpose: Record a conflict-finalization result.
  /// Inputs: [ok] whether conflict resolution upload succeeded.
  /// Returns: None.
  /// Side effects: Updates status fields and notifies status listeners.
  /// Notes: None.
  void recordFinalizeResult(bool ok) {
    if (ok) {
      _hasUnresolvedPersistedConflicts = false;
      _recordSuccess(runGeneration: _dirtyGeneration);
    } else {
      _recordFailure(
        'Failed to upload resolved sync conflicts',
        conflicts: false,
      );
    }
  }

  /// Purpose: Notify UI reload listeners when the local-data-changed flag is
  /// set.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Consumes the sticky flag and invokes reload callbacks when
  /// true.
  /// Notes: Manual sync / force operations call this so open pages reload.
  void notifyLocalDataChangedIfNeeded() {
    if (consumeLocalDataChanged?.call() ?? false) {
      _fireLocalDataChanged();
    }
  }

  /// Purpose: Notify UI reload listeners unconditionally.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Invokes every registered reload listener.
  /// Notes: Called after local replacements outside sync (restore, ZIP import).
  void notifyLocalDataChangedNow() {
    _fireLocalDataChanged();
  }

  /// Purpose: Start observing lifecycle, restore persisted state if available,
  /// subscribe to connectivity updates, and run the first sync.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Registers observer, starts periodic timer, kicks off an
  /// immediate sync.
  /// Notes: Idempotent; a second call while started is ignored.
  void start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    if (storage != null) _hydrating = restorePersistedState();
    _saveSub = localChanges?.listen((_) => notifySaved());
    _requestSyncNow();
    _periodic = Timer.periodic(periodicInterval, (_) {
      _requestSyncNow();
      _invokeSideEffect(onPeriodicTick);
    });
    final stream = connectivityStream;
    if (stream != null) {
      _connectivitySub = stream.listen((online) {
        if (online) {
          notifyNetworkRestored();
        }
      });
    }
  }

  /// Purpose: Stop observing lifecycle, cancel all timers, bump the run epoch,
  /// and signal any in-flight sync to cancel.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Cancels debounce/periodic/retry/connectivity timers,
  /// cancels connectivity subscription, invalidates in-flight results, and
  /// invokes [onCancelSync].
  /// Notes: An in-flight sync from an earlier epoch cannot mutate status or
  /// schedule follow-up runs after [stop] returns.
  void stop() {
    _runEpoch++;
    _cooldown?.cancel();
    _cooldown = null;
    unawaited(_saveSub?.cancel());
    _saveSub = null;
    _debounce?.cancel();
    _debounce = null;
    _periodic?.cancel();
    _periodic = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _connectivityTimer?.cancel();
    _connectivityTimer = null;
    _nextRetryAt = null;
    unawaited(_connectivitySub?.cancel());
    _connectivitySub = null;
    if (_started) {
      WidgetsBinding.instance.removeObserver(this);
      _started = false;
    }
    try {
      onCancelSync?.call();
    } catch (_) {}
  }

  /// Purpose: Schedule a trailing-edge debounced sync after a storage save
  /// while guaranteeing a bounded maximum wait under continuous writes.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Advances [dirtyGeneration], persists dirty state when
  /// [storage] is configured, and schedules/resets the debounce timer.
  /// Notes: Ignored before [start]. If a sync is already in flight, advancing
  /// [dirtyGeneration] guarantees a coalesced follow-up sync once it finishes.
  void notifySaved() {
    if (!_started) return;
    final now = _clock();
    final wasPending = hasPendingLocalChanges;
    _dirtyGeneration++;
    _firstDirtyAt ??= now;
    if (!_syncing &&
        !_hasPendingConflicts &&
        _healthState != SyncHealthState.dataAnomaly) {
      _healthState = SyncHealthState.pendingChanges;
    }
    unawaited(_persistDirtyState());
    if (!wasPending) _notifyStatusChanged();

    var delay = debounceDuration;
    final maxWait = maxDebounceWait;
    if (maxWait != null) {
      final ceiling = _firstDirtyAt!.add(maxWait);
      final remaining = ceiling.difference(now);
      if (remaining <= Duration.zero) {
        delay = Duration.zero;
      } else if (remaining < delay) {
        delay = remaining;
      }
    }

    _debounce?.cancel();
    _debounce = Timer(delay, () {
      _debounce = null;
      unawaited(_trySync());
    });
  }

  /// Purpose: Request an immediate sync, canceling any pending debounce or
  /// backoff timer.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Cancels debounce/retry timers and starts a guarded sync (or
  /// marks a follow-up if a sync is already executing).
  /// Notes: Multiple triggers arriving before `runSync()` begins coalesce into
  /// a single execution.
  void requestSyncNow() => _requestSyncNow();

  /// Purpose: Notify the scheduler that network connectivity has returned.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Debounces rapid network flaps, cancels backoff delay, and
  /// triggers sync if unsynced edits or prior errors exist.
  /// Notes: Safe no-op when stopped.
  void notifyNetworkRestored() {
    if (!_started) return;
    _connectivityTimer?.cancel();
    _connectivityTimer = Timer(connectivityDebounce, () {
      _connectivityTimer = null;
      if (!_started) return;
      final needsSync =
          hasPendingLocalChanges ||
          _retryTimer != null ||
          _hasUncertainWrites ||
          _healthState == SyncHealthState.waitingForNetwork ||
          _lastErrorCategory == SyncErrorCategory.networkUnavailable ||
          _lastErrorCategory == SyncErrorCategory.timeout;
      if (needsSync) {
        _retryTimer?.cancel();
        _retryTimer = null;
        _nextRetryAt = null;
        _requestSyncNow();
      }
    });
  }

  /// Purpose: Wait for any in-flight sync to settle and optionally flush
  /// pending unsynced edits within a bounded shutdown budget.
  /// Inputs: [timeout] maximum wait budget (default 5s) and [flushDirty]
  /// (default true).
  /// Returns: A future completing once drained or when [timeout] expires.
  /// Side effects: Persists dirty state and may run one bounded flush sync.
  /// Notes: Intended for desktop window-close or explicit shutdown hooks.
  Future<void> drain({
    Duration timeout = const Duration(seconds: 5),
    bool flushDirty = true,
  }) async {
    await _persistDirtyState();
    _debounce?.cancel();
    _debounce = null;
    if (flushDirty && hasPendingLocalChanges && !_syncing) {
      unawaited(_trySync());
    }
    final active = _activeSyncDone;
    if (active != null && !active.isCompleted) {
      try {
        await active.future.timeout(timeout);
      } catch (_) {}
    }
  }

  /// Purpose: React to application lifecycle transitions.
  /// Inputs: [state] new [AppLifecycleState].
  /// Returns: None.
  /// Side effects: On `resumed`, syncs immediately and runs [onResume]. On
  /// `paused`/`hidden`/`detached`, persists dirty intent and optionally flushes
  /// when [flushOnBackground] is true and local edits are pending.
  /// Notes: Non-resumed states perform no sync when no dirty changes exist.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _requestSyncNow();
      _invokeSideEffect(onResume);
      return;
    }
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      if (hasPendingLocalChanges) {
        unawaited(_persistDirtyState());
        if (flushOnBackground && !_syncing) {
          _requestSyncNow();
        }
      }
    }
  }

  /// Purpose: Cancel any pending debounce/retry timer and kick off a guarded
  /// sync (or record dirty intent if a sync is already running).
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Cancels pending debounce/retry timers; starts [_trySync].
  /// Notes: Internal helper.
  void _requestSyncNow() {
    _debounce?.cancel();
    _debounce = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _nextRetryAt = null;
    if (_syncing) {
      // If `runSync` has already started, advance dirty generation so a single
      // coalesced follow-up runs right after completion; if we are still in
      // the pre-runSync config gate, leave `_dirtyGeneration` alone so both
      // early triggers coalesce into one execution.
      if (_inRunSync) {
        _dirtyGeneration++;
        unawaited(_persistDirtyState());
      }
      return;
    }
    unawaited(_trySync());
  }

  bool _inRunSync = false;

  /// Purpose: Run one guarded sync attempt, track dirty-generation completion,
  /// isolate listener errors, and schedule follow-up or retry runs.
  /// Inputs: None.
  /// Returns: A future completing after the attempt settles.
  /// Side effects: Calls [isAutoSyncActive], [runSync],
  /// [consumeLocalDataChanged], persists state, and invokes listeners.
  /// Notes: Internal helper.
  Future<void> _trySync() async {
    if (_syncing) return;
    _syncing = true;
    final epoch = _runEpoch;
    final done = Completer<void>();
    _activeSyncDone = done;
    var ranSync = false;
    var capturedRunGen = _dirtyGeneration;
    var succeeded = false;
    try {
      if (_hydrating != null) await _hydrating;
      if (epoch != _runEpoch) return;
      final now = _clock();
      var earliest = _lastAttempt?.add(minimumInterval);
      if (_serverDeadline != null &&
          (earliest == null || _serverDeadline!.isAfter(earliest))) {
        earliest = _serverDeadline;
      }
      if (earliest != null && earliest.isAfter(now)) {
        if (_serverDeadline?.isAfter(now) ?? false) {
          _nextRetryAt = _serverDeadline;
        }
        _cooldown?.cancel();
        _cooldown = Timer(earliest.difference(now), () {
          if (_started && epoch == _runEpoch) unawaited(_trySync());
        });
        return;
      }
      _cooldown?.cancel();
      _cooldown = null;
      if (_serverDeadline != null) {
        _serverDeadline = null;
        _nextRetryAt = null;
      }
      if (!await isAutoSyncActive()) return;
      if (epoch != _runEpoch) return;
      _lastAttempt = _clock();

      // Snapshot generation right as `runSync` begins so triggers that arrived
      // while `isAutoSyncActive()` was pending fold into this single run,
      // while triggers arriving *during* `runSync()` advance past it.
      capturedRunGen = _dirtyGeneration;
      _firstDirtyAt = null;
      _healthState = SyncHealthState.syncing;
      _inRunSync = true;
      ranSync = true;

      final result = await runSync();
      if (epoch != _runEpoch) return;

      succeeded = result.success && !result.hasConflicts;
      _applyResult(
        result,
        runGeneration: capturedRunGen,
        scheduleRetry: enableRetryBackoff,
      );

      if (consumeLocalDataChanged?.call() ?? false) {
        _fireLocalDataChanged();
      }
    } catch (e) {
      if (epoch != _runEpoch) return;
      final category = _classifyException(e);
      _recordFailure(
        e.toString(),
        category: category,
        scheduleRetry: enableRetryBackoff,
      );
    } finally {
      _inRunSync = false;
      _syncing = false;
      if (identical(_activeSyncDone, done)) {
        _activeSyncDone = null;
      }
      if (!done.isCompleted) {
        done.complete();
      }
      // P1-01: If new edits arrived WHILE `runSync` was executing and this run
      // succeeded, schedule a coalesced follow-up sync immediately.
      if (ranSync &&
          succeeded &&
          epoch == _runEpoch &&
          _started &&
          _dirtyGeneration > _completedGeneration &&
          _debounce == null) {
        unawaited(_trySync());
      }
    }
  }

  /// Purpose: Apply a completed [AutoSyncResult] to status, health,
  /// generation completion, persistence, and backoff timers.
  /// Inputs: [result], [runGeneration], [scheduleRetry].
  /// Returns: None.
  /// Side effects: Updates status fields, may schedule [_retryTimer], persists
  /// state, and notifies status listeners.
  /// Notes: Internal helper.
  void _applyResult(
    AutoSyncResult result, {
    required int runGeneration,
    required bool scheduleRetry,
  }) {
    _lastWarnings = List<String>.unmodifiable(result.warnings);
    _hasUncertainWrites = result.hasUncertainWrites;
    if (result.hasConflicts) {
      _hasUnresolvedPersistedConflicts = true;
      _consecutiveRetryableFailures = 0;
      _recordFailure(
        'Sync conflicts require manual resolution'
        '${result.error != null ? ': ${result.error}' : ''}',
        conflicts: true,
        category: SyncErrorCategory.conflict,
        scheduleRetry: false,
      );
    } else if (!result.success) {
      final resolvedCategory = result.errorCategory == SyncErrorCategory.none
          ? inferSyncErrorCategoryFromMessage(result.error)
          : result.errorCategory;
      _recordFailure(
        result.error ?? 'Unknown sync failure',
        category: resolvedCategory,
        retryAfter: result.retryAfter,
        scheduleRetry: scheduleRetry,
      );
    } else {
      _hasUnresolvedPersistedConflicts = false;
      _consecutiveRetryableFailures = 0;
      _recordSuccess(runGeneration: runGeneration, warnings: result.warnings);
    }
  }

  /// Purpose: Run an optional side-effect hook, swallowing errors.
  /// Inputs: [hook].
  /// Returns: A future completing after the hook finishes or fails.
  /// Side effects: Hook-defined.
  /// Notes: Internal helper.
  Future<void> _invokeSideEffect(AutoSyncSideEffect? hook) async {
    if (hook == null) return;
    try {
      await hook();
    } catch (_) {}
  }

  /// Purpose: Record a successful sync and advance [completedGeneration].
  /// Inputs: [runGeneration] and optional [warnings].
  /// Returns: None.
  /// Side effects: Clears error/conflict/retry state, updates timestamps and
  /// health, persists state, and notifies status listeners.
  /// Notes: Internal helper.
  void _recordSuccess({
    required int runGeneration,
    List<String> warnings = const [],
  }) {
    final now = _clock();
    if (runGeneration > _completedGeneration) {
      _completedGeneration = runGeneration;
    }
    _retryTimer?.cancel();
    _retryTimer = null;
    _nextRetryAt = null;
    _lastSuccessAt = now;
    _serverDeadline = null;
    _lastConnectedAt = now;
    _lastDataSyncAt = now;
    if (warnings.isEmpty) {
      _lastImageSyncAt = now;
    }
    _lastError = null;
    _lastErrorCategory = SyncErrorCategory.none;
    _lastWarnings = List<String>.unmodifiable(warnings);
    _hasPendingConflicts = false;
    _hasUncertainWrites = false;
    _healthState = hasPendingLocalChanges
        ? SyncHealthState.pendingChanges
        : warnings.isNotEmpty
        ? SyncHealthState.partialSuccess
        : SyncHealthState.synced;
    unawaited(_persistDirtyState());
    _notifyStatusChanged();
  }

  /// Purpose: Record a failed sync or pending conflicts, scheduling task-level
  /// backoff retry when appropriate.
  /// Inputs: [error], [conflicts], [category], optional [retryAfter], and
  /// [scheduleRetry].
  /// Returns: None.
  /// Side effects: Updates status fields, may start [_retryTimer], persists
  /// state, and notifies status listeners.
  /// Notes: Internal helper.
  void _recordFailure(
    String error, {
    bool conflicts = false,
    SyncErrorCategory category = SyncErrorCategory.unknown,
    Duration? retryAfter,
    bool scheduleRetry = false,
  }) {
    final now = _clock();
    _lastFailureAt = now;
    _lastError = error;
    _lastErrorCategory = category;
    _hasPendingConflicts = conflicts;
    _healthState = conflicts
        ? SyncHealthState.pendingConflicts
        : _healthForFailure(category);

    _retryTimer?.cancel();
    _retryTimer = null;
    _nextRetryAt = null;
    if (scheduleRetry && !conflicts && _started && _isRetryable(category)) {
      final delay = _computeBackoffDelay(retryAfter);
      _nextRetryAt = now.add(delay);
      if (retryAfter != null) _serverDeadline = now.add(retryAfter);
      final retryEpoch = _runEpoch;
      _retryTimer = Timer(delay, () {
        _retryTimer = null;
        _nextRetryAt = null;
        if (_started && retryEpoch == _runEpoch) {
          unawaited(_trySync());
        }
      });
    }
    unawaited(_persistDirtyState());
    _notifyStatusChanged();
  }

  /// Purpose: Return whether a failure category warrants automatic retry.
  /// Inputs: [category].
  /// Returns: True for transient network, timeout, 5xx, lock, throttle, quota,
  /// or uncertain-write failures; false for auth/permission/anomaly/cancelled.
  /// Side effects: None.
  /// Notes: Internal helper.
  bool _isRetryable(SyncErrorCategory category) {
    return switch (category) {
      SyncErrorCategory.networkUnavailable ||
      SyncErrorCategory.timeout ||
      SyncErrorCategory.serverError ||
      SyncErrorCategory.remoteLocked ||
      SyncErrorCategory.rateLimited ||
      SyncErrorCategory.quotaExceeded ||
      SyncErrorCategory.uncertainWrite => true,
      _ => false,
    };
  }

  /// Purpose: Compute the next backoff delay, honoring server `Retry-After`
  /// when larger than the exponential schedule and adding optional jitter.
  /// Inputs: Optional [retryAfter].
  /// Returns: Delay duration.
  /// Side effects: Increments `_consecutiveRetryableFailures`.
  /// Notes: Internal helper.
  Duration _computeBackoffDelay(Duration? retryAfter) {
    final index = _consecutiveRetryableFailures.clamp(
      0,
      retryBackoffSteps.isEmpty ? 0 : retryBackoffSteps.length - 1,
    );
    _consecutiveRetryableFailures++;
    var base = retryBackoffSteps.isEmpty
        ? const Duration(seconds: 15)
        : retryBackoffSteps[index];
    if (retryAfter != null && retryAfter > base) {
      base = retryAfter;
    }
    final rng = _random;
    if (rng != null && base.inMilliseconds > 0) {
      // +/- 15% jitter to spread multi-device retry storms.
      final jitterMs = ((rng.nextDouble() * 0.30) - 0.15) * base.inMilliseconds;
      final adjusted = (base.inMilliseconds + jitterMs).round();
      final jittered = Duration(milliseconds: adjusted.clamp(100, 3600000));
      return retryAfter != null && retryAfter > jittered
          ? retryAfter
          : jittered;
    }
    return base;
  }

  /// Purpose: Map a [SyncErrorCategory] to [SyncHealthState].
  /// Inputs: [category].
  /// Returns: Matching [SyncHealthState].
  /// Side effects: None.
  /// Notes: Internal helper.
  SyncHealthState _healthForFailure(SyncErrorCategory category) {
    return switch (category) {
      SyncErrorCategory.networkUnavailable ||
      SyncErrorCategory.timeout => SyncHealthState.waitingForNetwork,
      SyncErrorCategory.remoteLocked => SyncHealthState.waitingForRemoteLock,
      SyncErrorCategory.dataAnomaly => SyncHealthState.dataAnomaly,
      SyncErrorCategory.uncertainWrite =>
        SyncHealthState.reconcilingUncertainWrite,
      _ => SyncHealthState.failed,
    };
  }

  /// Purpose: Classify an unhandled exception thrown by [runSync].
  /// Inputs: [error].
  /// Returns: Best-effort [SyncErrorCategory].
  /// Side effects: None.
  /// Notes: Internal helper.
  SyncErrorCategory _classifyException(Object error) {
    final text = error.toString().toLowerCase();
    if (text.contains('timeout')) return SyncErrorCategory.timeout;
    if (text.contains('socket') ||
        text.contains('network') ||
        text.contains('connection')) {
      return SyncErrorCategory.networkUnavailable;
    }
    return SyncErrorCategory.unknown;
  }

  /// Purpose: Persist current dirty generations and health metadata to disk
  /// when [storage] is supplied.
  /// Inputs: None.
  /// Returns: A future completing after best-effort persistence.
  /// Side effects: Writes `.sync_base/sync_state.json`.
  /// Notes: Waits for startup hydration and merges into the latest engine state.
  Future<void> _persistDirtyState() async {
    final adapter = storage;
    if (adapter == null) return;
    try {
      if (_hydrating != null) await _hydrating;
      final appDir = await adapter.getAppDir();
      await journalStore.updateState(
        appDir,
        (existing) => existing.copyWith(
          dirtyGeneration: max(existing.dirtyGeneration, _dirtyGeneration),
          completedGeneration: max(
            existing.completedGeneration,
            _completedGeneration,
          ),
          lastConnectedAt: _lastConnectedAt?.toUtc(),
          lastDataSyncAt: _lastDataSyncAt?.toUtc(),
          lastImageSyncAt: _lastImageSyncAt?.toUtc(),
          lastFailureAt: _lastFailureAt?.toUtc(),
          lastError: _lastError,
          clearLastError: _lastError == null,
          lastErrorCategory: _lastErrorCategory,
          nextRetryAt: (_nextRetryAt ?? _serverDeadline)?.toUtc(),
          clearNextRetryAt: _nextRetryAt == null && _serverDeadline == null,
          hasPendingConflicts:
              _hasPendingConflicts || _hasUnresolvedPersistedConflicts,
          hasUncertainWrites: _hasUncertainWrites,
          healthState: _healthState,
        ),
      );
    } catch (_) {}
  }

  /// Purpose: Invoke all reload listeners with a snapshot copy, isolating
  /// exceptions so one failing listener never disrupts others or sync state.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Invokes registered reload callbacks.
  /// Notes: Internal helper.
  void _fireLocalDataChanged() {
    for (final cb in List.of(_onLocalDataChanged)) {
      try {
        cb();
      } catch (_) {}
    }
  }

  /// Purpose: Invoke all status listeners with a snapshot copy, isolating
  /// exceptions per callback.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Invokes registered status callbacks.
  /// Notes: Internal helper.
  void _notifyStatusChanged() {
    for (final cb in List.of(_onStatusChanged)) {
      try {
        cb();
      } catch (_) {}
    }
  }
}
