/// Purpose: Generic WebDAV sync orchestration for app-supplied data modules,
/// hardened with persistent transaction journaling, uncertain-write
/// reconciliation, safe remote replacement, strict lock-lease ownership,
/// conflict re-verification, endpoint isolation, validation, and mass-deletion
/// guardrails.
/// Inputs: Storage adapter, ordered module registry, WebDAV config, and hooks.
/// Returns: Sync/force results, pending conflicts, progress, health state, and
/// sticky change signals.
/// Side effects: Reads and writes local data/base/lock/journal files and
/// remote WebDAV data, images, and upload locks.
/// Notes: Preserves invariants I1–I10, existing app facades, and wire-level
/// compatibility with earlier builds in the field.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../json/json_preservation.dart';
import '../modules/data_module.dart';
import '../replica/replica.dart';
import '../storage/atomic_io.dart';
import '../storage/storage_adapter.dart';
import 'sync_coordinator.dart';
import 'sync_journal.dart';
import 'sync_progress.dart';
import 'upload_lock.dart';
import 'webdav_client.dart';
import 'webdav_config.dart';

/// Purpose: Build a transport client for one supplied WebDAV configuration.
/// Inputs: [config] for the current manual/background operation.
/// Returns: A bound [WebDavClient].
/// Side effects: App/test-defined.
/// Notes: Per-call config preserves syncing with unsaved config-page values.
typedef WebDavClientFactory = WebDavClient Function(WebDAVConfig config);

/// Purpose: Supply the current time for lock creation and expiry tests.
/// Inputs: None.
/// Returns: Current time; the engine normalizes it to UTC.
/// Side effects: None.
/// Notes: Defaults to DateTime.now and is injectable for deterministic tests.
typedef SyncClock = DateTime Function();

/// Purpose: Generate stable client IDs and per-upload tokens.
/// Inputs: None.
/// Returns: A unique identifier string.
/// Side effects: Generator-defined.
/// Notes: Defaults to UUID v4 and is injectable for deterministic tests.
typedef SyncIdGenerator = String Function();

/// Purpose: Create a local recovery point (e.g. a backup bundle) before a
/// high-risk sync operation.
/// Inputs: [reason] machine-readable operation label (e.g. `forceDownload`).
/// Returns: A future completing after best-effort snapshot creation.
/// Side effects: App-defined (typically writes a local backup).
/// Notes: Failures are isolated so a recovery-point error is logged without
/// crashing callers unless the hook intentionally blocks.
typedef RecoveryPointHook = FutureOr<void> Function(String reason);

/// Outcome status of reading `webdav_config.json`.
enum ConfigLoadStatus { found, notFound, corrupted, readError }

/// Detailed result of reading `webdav_config.json`.
class ConfigLoadResult {
  /// Purpose: Create a config load result.
  /// Inputs: [status], optional [config] and [error].
  /// Returns: A new [ConfigLoadResult].
  /// Side effects: None.
  /// Notes: Distinguishes absent configuration from corrupt JSON or I/O errors.
  const ConfigLoadResult({required this.status, this.config, this.error});

  /// Discriminated read status.
  final ConfigLoadStatus status;

  /// Parsed config when [status] is [ConfigLoadStatus.found].
  final WebDAVConfig? config;

  /// Error text when [status] is corrupted or readError.
  final String? error;
}

/// Outcome status of reading one `.sync_base/<module>.json` snapshot.
enum BaseSnapshotStatus {
  found,
  neverInitialized,
  missingUnexpectedly,
  corrupted,
  readFailed,
}

/// Detailed result of reading one module's base snapshot.
class BaseSnapshotRead {
  /// Purpose: Create a base-snapshot read result.
  /// Inputs: [status], optional [content] and [error].
  /// Returns: A new [BaseSnapshotRead].
  /// Side effects: None.
  /// Notes: Prevents corrupt or unreadable bases from silently collapsing into
  /// a no-base last-writer-wins merge.
  const BaseSnapshotRead({required this.status, this.content, this.error});

  /// Discriminated read status.
  final BaseSnapshotStatus status;

  /// Raw base JSON when [status] is [BaseSnapshotStatus.found].
  final String? content;

  /// Failure details when corrupted or unreadable.
  final String? error;
}

/// Guardrail configuration for detecting abnormal remote mass deletions or
/// sudden empty datasets.
class MassDeletionPolicy {
  /// Purpose: Create a mass-deletion protection policy.
  /// Inputs: [enabled], [minBaseRecords], [minRemovedRecords],
  /// [maxDeletionRatio], and [protectMultiModuleDisappearance].
  /// Returns: A new [MassDeletionPolicy].
  /// Side effects: None.
  /// Notes: Defaults protect substantial real libraries (>= 20 records with
  /// >= 80% removal or sudden empty remote) without false positives on small
  /// libraries or test fixtures.
  const MassDeletionPolicy({
    this.enabled = true,
    this.minBaseRecords = 20,
    this.minRemovedRecords = 20,
    this.maxDeletionRatio = 0.80,
    this.protectMultiModuleDisappearance = true,
  });

  /// Whether anomaly detection is active.
  final bool enabled;

  /// Minimum baseline record count before mass-deletion checks activate.
  final int minBaseRecords;

  /// Minimum absolute record drop required to trigger non-empty mass-deletion
  /// protection.
  final int minRemovedRecords;

  /// Minimum removed fraction (`removed / baseCount`) to trigger protection.
  final double maxDeletionRatio;

  /// Pause if >= 2 previously synced modules simultaneously return HTTP 404
  /// while still present locally with existing bases (e.g. unmounted storage).
  final bool protectMultiModuleDisappearance;
}

/// Generic result of normal sync, force upload, or force download.
class EngineSyncResult {
  /// Purpose: Create an engine sync result.
  /// Inputs: [success], optional [error]/[pending], nonfatal [warnings], and
  /// optional classification/recovery metadata.
  /// Returns: A new immutable result.
  /// Side effects: None.
  /// Notes: Conflicts may coexist with success; callers check [hasConflicts].
  const EngineSyncResult({
    required this.success,
    this.error,
    this.pending,
    this.warnings = const [],
    this.errorCategory = SyncErrorCategory.none,
    this.retryAfter,
    this.hasUncertainWrites = false,
    this.hasDataAnomaly = false,
  });

  /// Whether all fatal/per-file engine work succeeded.
  final bool success;

  /// Joined fatal or per-file error text, if any.
  final String? error;

  /// Opaque pending module merges with unresolved conflicts.
  final EnginePendingSync? pending;

  /// Nonfatal image transfer/listing warnings.
  final List<String> warnings;

  /// Machine-readable classification of [error] when [success] is false.
  final SyncErrorCategory errorCategory;

  /// Optional server-requested retry delay (from HTTP `Retry-After`).
  final Duration? retryAfter;

  /// True when an upload timed out or dropped and requires reconciliation.
  final bool hasUncertainWrites;

  /// True when sync paused due to a mass-deletion or corrupted-base anomaly.
  final bool hasDataAnomaly;

  /// Purpose: Return whether unresolved module conflicts are present.
  /// Inputs: None.
  /// Returns: True when [pending] is non-null.
  /// Side effects: None.
  /// Notes: Mirrors all three apps' existing SyncResult.hasConflicts behavior.
  bool get hasConflicts => pending != null;

  /// Purpose: Return whether data succeeded but non-fatal warnings remain.
  /// Inputs: None.
  /// Returns: True when [success] is true, no conflicts exist, and [warnings]
  /// is non-empty.
  /// Side effects: None.
  /// Notes: None.
  bool get isPartialSuccess => success && !hasConflicts && warnings.isNotEmpty;
}

/// One pending module merge retained for later user resolution.
class EnginePendingModule {
  /// Purpose: Create pending state for one module.
  /// Inputs: [module] descriptor, pending [outcome], and optional snapshot
  /// hashes/ETag captured when the conflict was detected.
  /// Returns: A new immutable pending module.
  /// Side effects: None.
  /// Notes: Snapshot hashes let `finalizePendingSync` detect concurrent local
  /// or remote changes that arrived while the conflict dialog was open and
  /// safely re-merge instead of overwriting them.
  const EnginePendingModule({
    required this.module,
    required this.outcome,
    this.localHash,
    this.remoteHash,
    this.baseHash,
    this.remoteEtag,
    this.endpointId,
    this.configGeneration,
  });

  /// App-owned module descriptor.
  final DataModule module;

  /// Pending merge outcome and resolver.
  final ModuleMergeOutcome outcome;

  /// SHA-256 of the local file when this conflict was detected.
  final String? localHash;

  /// SHA-256 of the remote file when this conflict was detected.
  final String? remoteHash;

  /// SHA-256 of the base snapshot when this conflict was detected.
  final String? baseHash;

  /// Strong ETag of the remote file when this conflict was detected.
  final String? remoteEtag;

  /// Endpoint identity fingerprint when this conflict was detected.
  final String? endpointId;

  /// Coordinator config generation when this conflict was detected.
  final int? configGeneration;

  /// Purpose: Expose the app-owned typed merge state to a P3 facade.
  /// Inputs: None.
  /// Returns: Opaque state supplied by the module merge callback.
  /// Side effects: None.
  /// Notes: The shared engine never inspects this value.
  Object? get state => outcome.state;
}

/// Ordered pending sync state spanning one or more modules.
class EnginePendingSync {
  /// Purpose: Create immutable pending sync state.
  /// Inputs: [modules] in registry/sync order.
  /// Returns: A new pending state.
  /// Side effects: None.
  /// Notes: Conflict summaries are also persisted in `.sync_base/pending_conflicts.json`
  /// so restart awareness survives process exit.
  EnginePendingSync(Iterable<EnginePendingModule> modules)
    : modules = List<EnginePendingModule>.unmodifiable(modules);

  /// Pending modules in behaviorally significant registry order.
  final List<EnginePendingModule> modules;

  /// Purpose: Flatten conflicts in module and callback order.
  /// Inputs: None.
  /// Returns: A newly allocated conflict list.
  /// Side effects: None.
  /// Notes: Facades can rebuild their existing typed allConflicts views.
  List<ModuleConflict> get allConflicts => [
    for (final module in modules) ...module.outcome.conflicts,
  ];

  /// Purpose: Look up pending state by persisted module ID.
  /// Inputs: [moduleId].
  /// Returns: Matching pending module, or null.
  /// Side effects: None.
  /// Notes: IDs are unique because ModuleRegistry validates them.
  EnginePendingModule? forModuleId(String moduleId) {
    for (final module in modules) {
      if (module.module.moduleId == moduleId) return module;
    }
    return null;
  }
}

/// Mutable runtime lease tracker for one held remote `.lock` session.
class _ActiveLease {
  /// Purpose: Create a lease tracker around an acquired [UploadSession].
  /// Inputs: [session] and [ttl].
  /// Returns: A new [_ActiveLease].
  /// Side effects: Starts a monotonic stopwatch for sleep/suspend detection.
  /// Notes: Internal helper.
  _ActiveLease({required this.session, required this.ttl})
    : _stopwatch = Stopwatch()..start();

  final UploadSession session;
  final Duration ttl;
  final Stopwatch _stopwatch;
  bool lost = false;
  String? lostReason;

  /// Purpose: Mark this lease as freshly confirmed on the remote server.
  /// Inputs: None.
  /// Returns: None.
  /// Side effects: Resets the monotonic elapsed stopwatch.
  /// Notes: None.
  void markRefreshed() {
    _stopwatch
      ..reset()
      ..start();
  }

  /// Purpose: Mark this lease lost so no further writes may proceed.
  /// Inputs: [reason].
  /// Returns: None.
  /// Side effects: Sets [lost] and [lostReason].
  /// Notes: None.
  void markLost(String reason) {
    lost = true;
    lostReason ??= reason;
  }

  /// Purpose: Report whether monotonic time since last confirmed refresh has
  /// approached or exceeded the lock TTL (e.g. after device sleep/suspend).
  /// Inputs: None.
  /// Returns: True when elapsed >= 80% of [ttl].
  /// Side effects: None.
  /// Notes: None.
  bool get isLeaseSuspect =>
      _stopwatch.elapsedMilliseconds >= (ttl.inMilliseconds * 0.8).round();
}

/// Generic sync engine parameterized by app-owned storage and data modules.
class WebDavSyncEngine {
  /// Purpose: Create a generic WebDAV sync engine.
  /// Inputs: [storage], ordered [modules], [defaultRemotePath], optional
  /// download/upload/safety policies, and deterministic client/clock/ID seams.
  /// Returns: A new engine instance.
  /// Side effects: Creates a progress notifier.
  /// Notes: One long-lived instance per app preserves the operation guard,
  /// sticky local-change flag, and progress state used by existing facades.
  WebDavSyncEngine({
    required this.storage,
    this.workspace,
    required this.modules,
    required this.defaultRemotePath,
    this.failFastOnDownloadError = false,
    this.safeUploadStrategy = SafeUploadStrategy.nextcloudChunkingAuto,
    this.conditionalDataUploads = false,
    this.conditionalImageUploads = false,
    this.rejectCorruptRemoteLock = false,
    this.useProcessLock = true,
    this.validateImageHeaders = false,
    this.maxLocalRemergeAttempts = 3,
    this.maxSyncDuration = const Duration(minutes: 10),
    this.massDeletionPolicy = const MassDeletionPolicy(),
    this.journalStore = const SyncJournalStore(),
    this.onCreateRecoveryPoint,
    WebDavClientFactory? clientFactory,
    SyncClock? clock,
    SyncIdGenerator? idGenerator,
  }) : _customClientFactory = clientFactory,
       _clock = clock ?? DateTime.now,
       _idGenerator = idGenerator ?? (() => const Uuid().v4());

  static const _configFileName = 'webdav_config.json';
  static const _syncBaseDirName = '.sync_base';
  static const _clientIdFileName = 'client_id.txt';
  static const _localLockFileName = 'upload_lock.json';
  static const _imagesDirName = 'images';

  /// App-supplied active storage root.
  final StorageAdapter storage;
  final ReplicaWorkspace? workspace;

  /// Ordered app module registry.
  final ModuleRegistry modules;

  /// Per-app fallback path used only when persisted `remotePath` is absent.
  final String defaultRemotePath;

  /// Whether a normal-sync download error aborts immediately.
  final bool failFastOnDownloadError;

  /// Strategy used when replacing an existing remote data file.
  final SafeUploadStrategy safeUploadStrategy;

  /// Whether data JSON uploads send `If-Match`/`If-None-Match` preconditions
  /// and automatically re-merge on HTTP 412.
  final bool conditionalDataUploads;

  /// Whether new image uploads send `If-None-Match: *` and verify collisions.
  final bool conditionalImageUploads;

  /// Whether a malformed remote `.lock` aborts sync instead of being replaced
  /// conditionally.
  final bool rejectCorruptRemoteLock;

  /// Whether to acquire a best-effort advisory OS process lock under
  /// `.sync_base/process.lock` during sync runs.
  final bool useProcessLock;

  /// Whether downloaded image bytes must also match known image magic headers.
  final bool validateImageHeaders;

  /// Maximum bounded re-merge attempts when concurrent local saves arrive
  /// during sync.
  final int maxLocalRemergeAttempts;

  /// Overall deadline cap for one sync transaction.
  final Duration maxSyncDuration;

  /// Mass-deletion and sudden-empty anomaly protection policy.
  final MassDeletionPolicy massDeletionPolicy;

  /// Persistent journal, endpoint-identity, health-state, and diagnostic store.
  final SyncJournalStore journalStore;

  /// Optional callback invoked before high-risk operations to create a local
  /// recovery point.
  final RecoveryPointHook? onCreateRecoveryPoint;

  final WebDavClientFactory? _customClientFactory;
  final SyncClock _clock;
  final SyncIdGenerator _idGenerator;

  bool _syncing = false;
  bool _localDataChanged = false;
  SyncCancellationToken? _activeCancelToken;

  /// Live progress for normal sync and force operations.
  final ValueNotifier<SyncProgress> progress = ValueNotifier(SyncProgress.idle);

  /// Purpose: Build a transport client bound to [config] and [token].
  /// Inputs: [config] and [token].
  /// Returns: A [WebDavClient] instance.
  /// Side effects: None.
  /// Notes: Uses [_customClientFactory] when injected (tests), otherwise links
  /// [token] directly into [WebDavClient] for immediate socket abort.
  WebDavClient _buildClient(WebDAVConfig config, SyncCancellationToken token) {
    final custom = _customClientFactory;
    if (custom != null) return custom(config);
    return WebDavClient(config, cancellationToken: token);
  }

  /// Purpose: Cancel any in-flight sync operation on this engine.
  /// Inputs: Optional [reason].
  /// Returns: None.
  /// Side effects: Signals the active cancellation token, aborting owned HTTP
  /// requests cleanly.
  /// Notes: Safe no-op when idle.
  void cancelCurrentSync([String reason = 'Cancelled by caller']) {
    _activeCancelToken?.cancel(reason);
  }

  /// Purpose: Read and reset the sticky local-data-changed signal.
  /// Inputs: None.
  /// Returns: Whether unconsumed engine work changed local data or images.
  /// Side effects: Resets the internal flag to false.
  /// Notes: The flag means "since last consume," not only the last operation.
  bool consumeLocalDataChanged() {
    final changed = _localDataChanged;
    _localDataChanged = false;
    return changed;
  }

  /// Purpose: Read the persisted device-local sync health state.
  /// Inputs: None.
  /// Returns: [PersistedSyncState] from `.sync_base/sync_state.json`.
  /// Side effects: Reads local disk.
  /// Notes: None.
  Future<PersistedSyncState> readPersistedState() async {
    final appDir = await storage.getAppDir();
    return journalStore.readState(appDir);
  }

  /// Purpose: Read persisted unresolved conflict summaries from disk.
  /// Inputs: None.
  /// Returns: List of [PersistedPendingConflict].
  /// Side effects: Reads `.sync_base/pending_conflicts.json`.
  /// Notes: None.
  Future<List<PersistedPendingConflict>> readPersistedConflicts() async {
    final appDir = await storage.getAppDir();
    return journalStore.readPendingConflicts(appDir);
  }

  /// Purpose: Read privacy-safe diagnostic sync events from disk.
  /// Inputs: None.
  /// Returns: List of [SyncDiagnosticEvent] entries oldest-first.
  /// Side effects: Reads `.sync_base/sync_diag.jsonl`.
  /// Notes: None.
  Future<List<SyncDiagnosticEvent>> readDiagnostics() async {
    final appDir = await storage.getAppDir();
    return journalStore.readDiagnostics(appDir);
  }

  /// Purpose: Load `webdav_config.json` with discriminated status separating
  /// absent, corrupted, and unreadable configs.
  /// Inputs: None.
  /// Returns: [ConfigLoadResult].
  /// Side effects: Performs local file-system I/O.
  /// Notes: Missing/null `remotePath` receives [defaultRemotePath]; an explicit
  /// empty string remains empty.
  Future<ConfigLoadResult> loadConfigDetailed() async {
    try {
      final appDir = await storage.getAppDir();
      final file = File(
        p.join(
          ReplicaWorkspace.protocolDirectory(appDir).path,
          _configFileName,
        ),
      );
      if (!await file.exists()) {
        return const ConfigLoadResult(status: ConfigLoadStatus.notFound);
      }
      final String raw;
      try {
        raw = await file.readAsString();
      } catch (error) {
        return ConfigLoadResult(
          status: ConfigLoadStatus.readError,
          error: '$error',
        );
      }
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! Map) {
          return const ConfigLoadResult(
            status: ConfigLoadStatus.corrupted,
            error: 'webdav_config.json root is not a JSON object',
          );
        }
        final json = Map<String, dynamic>.from(decoded);
        if (!json.containsKey('remotePath') || json['remotePath'] == null) {
          json['remotePath'] = defaultRemotePath;
        }
        return ConfigLoadResult(
          status: ConfigLoadStatus.found,
          config: WebDAVConfig.fromJson(json),
        );
      } catch (error) {
        return ConfigLoadResult(
          status: ConfigLoadStatus.corrupted,
          error: '$error',
        );
      }
    } catch (error) {
      return ConfigLoadResult(
        status: ConfigLoadStatus.readError,
        error: '$error',
      );
    }
  }

  /// Purpose: Load `webdav_config.json` from the active app directory.
  /// Inputs: None.
  /// Returns: Parsed config, or null when absent/malformed/unreadable.
  /// Side effects: Performs local file-system I/O.
  /// Notes: Backward-compatible wrapper over [loadConfigDetailed].
  Future<WebDAVConfig?> loadConfig() async {
    final loaded = await loadConfigDetailed();
    return loaded.status == ConfigLoadStatus.found ? loaded.config : null;
  }

  /// Purpose: Save `webdav_config.json` in the active app directory and bump
  /// the directory's configuration epoch when the endpoint changed.
  /// Inputs: [config].
  /// Returns: A future completing after atomic replacement.
  /// Side effects: Writes plaintext WebDAV credentials and cancels obsolete
  /// in-flight syncs if server/account/remotePath changed.
  /// Notes: Uses compact jsonEncode to preserve the existing config format.
  Future<void> saveConfig(WebDAVConfig config) async {
    final appDir = await storage.getAppDir();
    if (workspace != null && !await workspace!.accepts(config)) {
      throw StateError('Different sync target');
    }
    final previous = await loadConfig();
    final file = File(
      p.join(ReplicaWorkspace.protocolDirectory(appDir).path, _configFileName),
    );
    await atomicWriteString(file, jsonEncode(config.toJson()));
    if (previous != null) {
      final prevId = SyncEndpointIdentity.fromConfig(
        previous,
        defaultRemotePath: defaultRemotePath,
      );
      final nextId = SyncEndpointIdentity.fromConfig(
        config,
        defaultRemotePath: defaultRemotePath,
      );
      if (prevId != nextId || (previous.autoSync && !config.autoSync)) {
        SyncOperationCoordinator.forDirectory(
          appDir,
        ).bumpConfigGeneration('WebDAV configuration updated');
      }
    }
  }

  /// Purpose: Delete `webdav_config.json` when present and invalidate any
  /// obsolete in-flight sync epoch.
  /// Inputs: None.
  /// Returns: A future completing after deletion (no-op if absent).
  /// Side effects: Removes the config file only; `.sync_base/` stays intact.
  /// Notes: Bumps the coordinator config generation so an in-flight sync stops.
  Future<void> deleteConfig() async {
    final appDir = await storage.getAppDir();
    SyncOperationCoordinator.forDirectory(
      appDir,
    ).bumpConfigGeneration('WebDAV configuration deleted');
    final owner = ReplicaWorkspace.protocolDirectory(appDir);
    final file = File(p.join(owner.path, _configFileName));
    if (!identical(owner, appDir) && workspace != null) {
      // Disconnect must not leave a second copy of this account's credentials.
      final previous = File(p.join(appDir.path, _configFileName));
      if (await previous.exists()) {
        final old =
            jsonDecode(await previous.readAsString()) as Map<String, dynamic>;
        old['remotePath'] ??= defaultRemotePath;
        if (await workspace!.accepts(WebDAVConfig.fromJson(old))) {
          await previous.delete();
        }
      }
    }
    if (await file.exists()) await file.delete();
  }

  /// Purpose: Test a supplied WebDAV configuration with structured diagnostics.
  /// Inputs: [config] (possibly unsaved values from the config page).
  /// Returns: [ConnectionCheckResult].
  /// Side effects: Performs one PROPFIND Depth:0 request and closes owned HTTP
  /// resources.
  /// Notes: None.
  Future<ConnectionCheckResult> checkConnection(WebDAVConfig config) async {
    final token = SyncCancellationToken();
    final client = _buildClient(config, token);
    try {
      return await client.checkConnection();
    } finally {
      client.close();
    }
  }

  /// Purpose: Test a supplied WebDAV configuration.
  /// Inputs: [config] (possibly unsaved values from the config page).
  /// Returns: True on HTTP 207 or 404.
  /// Side effects: Performs one PROPFIND Depth:0 request.
  /// Notes: Delegates to [checkConnection].
  Future<bool> testConnection(WebDAVConfig config) async =>
      (await checkConnection(config)).reachable;

  /// Purpose: Run normal lock-protected multi-module synchronization.
  /// Inputs: [config], [autoResolve] (false at every production call site, I4),
  /// and optional [cancellationToken].
  /// Returns: [EngineSyncResult] with errors, pending conflicts, warnings, and
  /// classification metadata.
  /// Side effects: Acquires remote/local locks, merges/writes local files,
  /// uploads data/images, updates base snapshots, persists journal/health
  /// state, and updates [progress].
  /// Notes: Shares mutual exclusion with finalize and force operations via both
  /// `_syncing` and [SyncOperationCoordinator].
  Future<EngineSyncResult> sync(
    WebDAVConfig config, {
    bool autoResolve = false,
    SyncCancellationToken? cancellationToken,
  }) async {
    if (_syncing) {
      return const EngineSyncResult(
        success: false,
        error: 'Sync already in progress',
        errorCategory: SyncErrorCategory.conflict,
      );
    }
    _syncing = true;
    _reportProgress(SyncPhase.connecting);
    try {
      final appDir = await storage.getAppDir();
      final coordinator = SyncOperationCoordinator.forDirectory(appDir);
      final baseDir = useProcessLock ? await _getBaseDir(appDir) : null;
      final run = await coordinator.tryRunExclusive<EngineSyncResult>(
        SyncOperationKind.sync,
        (token) async {
          _activeCancelToken = token;
          try {
            if (!identical(
                  ReplicaWorkspace.protocolDirectory(appDir),
                  appDir,
                ) ||
                (workspace != null && !await workspace!.needsRecovery())) {
              return const EngineSyncResult(
                success: false,
                error: 'Record sync required',
              );
            }
            if (workspace != null) {
              const journal = SyncJournalStore();
              final endpoint = SyncEndpointIdentity.fromConfig(
                config,
                defaultRemotePath: defaultRemotePath,
              );
              final previous = await journal.readEndpointIdentity(appDir);
              final pending = await journal.readJournal(appDir);
              if (previous != null && previous != endpoint ||
                  pending != null &&
                      pending.hasUncertainWrites &&
                      pending.endpointId != endpoint.fingerprint) {
                return const EngineSyncResult(
                  success: false,
                  error: 'Original sync destination required',
                );
              }
            }
            return await _syncLocked(
              config,
              appDir: appDir,
              coordinator: coordinator,
              token: token,
              autoResolve: autoResolve,
            );
          } finally {
            if (identical(_activeCancelToken, token)) {
              _activeCancelToken = null;
            }
          }
        },
        processLockBaseDir: baseDir,
        externalToken: cancellationToken,
      );
      if (!run.acquired) {
        final busyResult = EngineSyncResult(
          success: false,
          error: run.processLockContended
              ? 'Another app instance is syncing this data folder.'
              : 'Sync already in progress',
          errorCategory: SyncErrorCategory.conflict,
        );
        _reportProgress(SyncPhase.error, detail: busyResult.error);
        return busyResult;
      }
      final result = run.value!;
      _reportProgress(
        result.success ? SyncPhase.done : SyncPhase.error,
        detail: result.error,
      );
      return result;
    } finally {
      _syncing = false;
    }
  }

  /// Purpose: Upload complete user-resolved pending module JSON after
  /// verifying completeness, endpoint identity, and concurrent changes.
  /// Inputs: [config], [pending] from a prior sync, [resolutionsByModule]
  /// keyed by `DataModule.moduleId` then `ModuleConflict.resolutionKey`.
  /// Returns: True when every pending module was verified, written, uploaded,
  /// and based.
  /// Side effects: Coordinates exclusively with sync/force/restore, reacquires
  /// `.lock`, re-downloads remote files, re-merges if either side changed while
  /// the dialog was open, writes local files, uploads, saves bases, and clears
  /// persisted pending conflicts.
  /// Notes: Returns false without uploading if any required conflict choice is
  /// missing, if the remote is unreadable, or if a conflicting record changed
  /// again after the user saw it.
  Future<bool> finalizePendingSync(
    WebDAVConfig config,
    EnginePendingSync pending,
    Map<String, Map<String, Object?>> resolutionsByModule, {
    SyncCancellationToken? cancellationToken,
  }) async {
    if (_syncing) return false;
    if (pending.modules.isEmpty) return true;

    // P1-17: Every required conflict must have an explicit user resolution.
    for (final pendingModule in pending.modules) {
      final choices =
          resolutionsByModule[pendingModule.module.moduleId] ?? const {};
      for (final conflict in pendingModule.outcome.conflicts) {
        if (!choices.containsKey(conflict.resolutionKey) ||
            choices[conflict.resolutionKey] == null) {
          return false;
        }
      }
    }

    _syncing = true;
    try {
      final appDir = await storage.getAppDir();
      final coordinator = SyncOperationCoordinator.forDirectory(appDir);
      final baseDir = useProcessLock ? await _getBaseDir(appDir) : null;
      final run = await coordinator.tryRunExclusive<bool>(
        SyncOperationKind.finalize,
        (token) async {
          _activeCancelToken = token;
          try {
            if (!identical(
              ReplicaWorkspace.protocolDirectory(appDir),
              appDir,
            )) {
              return false;
            }
            return await _finalizePendingSyncLocked(
              config,
              appDir: appDir,
              coordinator: coordinator,
              token: token,
              pending: pending,
              resolutionsByModule: resolutionsByModule,
            );
          } finally {
            if (identical(_activeCancelToken, token)) {
              _activeCancelToken = null;
            }
          }
        },
        processLockBaseDir: baseDir,
        externalToken: cancellationToken,
      );
      return run.acquired && (run.value ?? false);
    } catch (_) {
      return false;
    } finally {
      _syncing = false;
    }
  }

  /// Purpose: Force-upload every existing local module without merge.
  /// Inputs: [config] and optional [cancellationToken].
  /// Returns: [EngineSyncResult] with any error or image warnings.
  /// Side effects: Validates local modules, optionally invokes
  /// [onCreateRecoveryPoint], acquires `.lock`, overwrites remote modules,
  /// uploads referenced images, saves bases, and updates [progress].
  /// Notes: Never auto-resumes on restart if interrupted midway.
  Future<EngineSyncResult> forceUpload(
    WebDAVConfig config, {
    SyncCancellationToken? cancellationToken,
  }) async {
    if (workspace != null) {
      return const EngineSyncResult(
        success: false,
        error: 'Force upload unavailable',
      );
    }
    if (_syncing) {
      return const EngineSyncResult(
        success: false,
        error: 'Sync already in progress',
        errorCategory: SyncErrorCategory.conflict,
      );
    }
    _syncing = true;
    _reportProgress(SyncPhase.connecting);
    try {
      final appDir = await storage.getAppDir();
      final coordinator = SyncOperationCoordinator.forDirectory(appDir);
      final baseDir = useProcessLock ? await _getBaseDir(appDir) : null;
      final run = await coordinator.tryRunExclusive<EngineSyncResult>(
        SyncOperationKind.forceUpload,
        (token) async {
          _activeCancelToken = token;
          try {
            if (!identical(
              ReplicaWorkspace.protocolDirectory(appDir),
              appDir,
            )) {
              return const EngineSyncResult(
                success: false,
                error: 'Record sync required',
              );
            }
            return await _forceUploadLocked(
              config,
              appDir: appDir,
              coordinator: coordinator,
              token: token,
            );
          } finally {
            if (identical(_activeCancelToken, token)) {
              _activeCancelToken = null;
            }
          }
        },
        processLockBaseDir: baseDir,
        externalToken: cancellationToken,
      );
      if (!run.acquired) {
        final busyResult = EngineSyncResult(
          success: false,
          error: run.processLockContended
              ? 'Another app instance is syncing this data folder.'
              : 'Sync already in progress',
          errorCategory: SyncErrorCategory.conflict,
        );
        _reportProgress(SyncPhase.error, detail: busyResult.error);
        return busyResult;
      }
      final result = run.value!;
      _reportProgress(
        result.success ? SyncPhase.done : SyncPhase.error,
        detail: result.error,
      );
      return result;
    } finally {
      _syncing = false;
    }
  }

  /// Purpose: Force-download remote modules without merge or remote lock using
  /// two-phase validation before touching local files.
  /// Inputs: [config] and optional [cancellationToken].
  /// Returns: [EngineSyncResult] with any error or missing-file/image warnings.
  /// Side effects: Downloads and validates all remote modules first, optionally
  /// invokes [onCreateRecoveryPoint], atomically writes local files and bases
  /// (with rollback on partial disk write failure), downloads referenced
  /// images, and updates [progress].
  /// Notes: Download-only and lock-free (matching existing tests and goldens).
  Future<EngineSyncResult> forceDownload(
    WebDAVConfig config, {
    SyncCancellationToken? cancellationToken,
  }) async {
    if (workspace != null) {
      return const EngineSyncResult(
        success: false,
        error: 'Force download unavailable',
      );
    }
    if (_syncing) {
      return const EngineSyncResult(
        success: false,
        error: 'Sync already in progress',
        errorCategory: SyncErrorCategory.conflict,
      );
    }
    _syncing = true;
    _reportProgress(SyncPhase.connecting);
    try {
      final appDir = await storage.getAppDir();
      final coordinator = SyncOperationCoordinator.forDirectory(appDir);
      final baseDir = useProcessLock ? await _getBaseDir(appDir) : null;
      final run = await coordinator.tryRunExclusive<EngineSyncResult>(
        SyncOperationKind.forceDownload,
        (token) async {
          _activeCancelToken = token;
          try {
            if (!identical(
              ReplicaWorkspace.protocolDirectory(appDir),
              appDir,
            )) {
              return const EngineSyncResult(
                success: false,
                error: 'Record sync required',
              );
            }
            return await _forceDownloadLocked(
              config,
              appDir: appDir,
              coordinator: coordinator,
              token: token,
            );
          } finally {
            if (identical(_activeCancelToken, token)) {
              _activeCancelToken = null;
            }
          }
        },
        processLockBaseDir: baseDir,
        externalToken: cancellationToken,
      );
      if (!run.acquired) {
        final busyResult = EngineSyncResult(
          success: false,
          error: run.processLockContended
              ? 'Another app instance is syncing this data folder.'
              : 'Sync already in progress',
          errorCategory: SyncErrorCategory.conflict,
        );
        _reportProgress(SyncPhase.error, detail: busyResult.error);
        return busyResult;
      }
      final result = run.value!;
      _reportProgress(
        result.success ? SyncPhase.done : SyncPhase.error,
        detail: result.error,
      );
      return result;
    } finally {
      _syncing = false;
    }
  }

  /// Purpose: Publish one progress snapshot.
  /// Inputs: [phase], optional [detail], [current], and [total].
  /// Returns: None.
  /// Side effects: Mutates [progress] notifier value.
  /// Notes: Internal helper.
  void _reportProgress(
    SyncPhase phase, {
    String? detail,
    int current = 0,
    int total = 0,
  }) {
    progress.value = SyncProgress(
      phase,
      detail: detail,
      current: current,
      total: total,
    );
  }

  /// Purpose: Invoke [onCreateRecoveryPoint] safely without failing callers.
  /// Inputs: [reason] and [appDir].
  /// Returns: A future completing after best-effort recovery-point creation.
  /// Side effects: Invokes app recovery-point hook and logs diagnostics.
  /// Notes: Internal helper.
  Future<void> _invokeRecoveryPoint(Directory appDir, String reason) async {
    final hook = onCreateRecoveryPoint;
    if (hook == null) return;
    try {
      await hook(reason);
      await journalStore.appendDiagnostic(
        appDir,
        SyncDiagnosticEvent(
          timestamp: _clock().toUtc(),
          event: 'RecoveryPointCreated',
          detail: reason,
        ),
      );
    } catch (_) {
      await journalStore.appendDiagnostic(
        appDir,
        SyncDiagnosticEvent(
          timestamp: _clock().toUtc(),
          event: 'RecoveryPointFailed',
          detail: reason,
        ),
      );
    }
  }

  /// Purpose: Return the current UTC time adjusted for observed server clock
  /// skew when a response supplied a valid HTTP `Date` header.
  /// Inputs: [client] and optional [serverDate] from the latest response.
  /// Returns: Effective UTC [DateTime].
  /// Side effects: None.
  /// Notes: Prevents false lock-expiry takeover when client clocks drift.
  DateTime _effectiveNowUtc(WebDavClient client, {DateTime? serverDate}) {
    if (serverDate != null) return serverDate.toUtc();
    final skew = client.lastServerClockSkew;
    if (skew != null) return _clock().toUtc().add(skew);
    return _clock().toUtc();
  }

  /// Purpose: Execute the normal sync body while holding exclusive coordination
  /// and a remote upload lock.
  /// Inputs: [config], [appDir], [coordinator], [token], [autoResolve].
  /// Returns: [EngineSyncResult].
  /// Side effects: Ensures remote directory, enforces endpoint namespace
  /// isolation, reconciles prior interrupted transactions, acquires/releases
  /// `.lock`, merges/validates/uploads modules, syncs images, and updates
  /// persisted state/diagnostics.
  /// Notes: Internal helper.
  Future<EngineSyncResult> _syncLocked(
    WebDAVConfig config, {
    required Directory appDir,
    required SyncOperationCoordinator coordinator,
    required SyncCancellationToken token,
    required bool autoResolve,
  }) async {
    final client = _buildClient(config, token);
    final deadline = _clock().toUtc().add(maxSyncDuration);
    final startConfigGen = coordinator.configGeneration;
    final endpoint = SyncEndpointIdentity.fromConfig(
      config,
      defaultRemotePath: defaultRemotePath,
    );
    _ActiveLease? lease;
    SyncJournalEntry? activeJournal;
    var chunkingUnsupportedForSession = false;
    var moveUnsupportedForSession = false;

    void checkCanContinue() {
      token.throwIfCancelled();
      if (coordinator.configGeneration != startConfigGen) {
        throw const SyncCancelledException('Configuration changed during sync');
      }
      if (_clock().toUtc().isAfter(deadline)) {
        throw TimeoutException(
          'Sync exceeded maximum duration',
          maxSyncDuration,
        );
      }
      if (lease != null && lease.lost) {
        throw StateError(lease.lostReason ?? 'Upload lock was lost');
      }
    }

    try {
      final nsSwitch = await journalStore.ensureEndpointNamespace(
        appDir,
        endpoint,
        modules.modules.map((m) => m.fileName),
      );
      if (nsSwitch.switched) {
        await _invokeRecoveryPoint(appDir, 'endpointSwitch');
        await journalStore.appendDiagnostic(
          appDir,
          SyncDiagnosticEvent(
            timestamp: _clock().toUtc(),
            event: 'EndpointNamespaceSwitched',
            generation: startConfigGen,
          ),
        );
      }

      final persistedState = await journalStore.readState(appDir);
      final priorJournal = await journalStore.readJournal(appDir);
      if (priorJournal != null &&
          priorJournal.endpointId == endpoint.fingerprint) {
        await journalStore.appendDiagnostic(
          appDir,
          SyncDiagnosticEvent(
            timestamp: _clock().toUtc(),
            event: 'InterruptedJournalDetected',
            detail:
                'kind=${priorJournal.operationKind.name},uncertain=${priorJournal.hasUncertainWrites}',
          ),
        );
      }

      final mkcol = await client.ensureRemoteDirChecked();
      if (!mkcol.ok && mkcol.errorCategory == SyncErrorCategory.authFailed) {
        await _recordFailedState(
          appDir,
          persistedState,
          endpointId: endpoint.fingerprint,
          error: mkcol.error ?? 'HTTP 401',
          category: SyncErrorCategory.authFailed,
        );
        return EngineSyncResult(
          success: false,
          error: mkcol.error ?? 'HTTP 401',
          errorCategory: SyncErrorCategory.authFailed,
        );
      }
      checkCanContinue();

      final clientId = await _loadClientId(appDir);
      final prepared = await _prepareInterruptedUpload(
        client,
        appDir,
        clientId,
        priorJournal: priorJournal,
      );
      if (prepared.error != null) {
        await _recordFailedState(
          appDir,
          persistedState,
          endpointId: endpoint.fingerprint,
          error: prepared.error!,
          category: prepared.errorCategory,
          retryAfter: prepared.retryAfter,
        );
        return EngineSyncResult(
          success: false,
          error: prepared.error,
          errorCategory: prepared.errorCategory,
          retryAfter: prepared.retryAfter,
        );
      }
      checkCanContinue();

      final acquired = await _acquireUploadSession(
        client,
        appDir,
        clientId,
        resumeToken: prepared.resumeToken,
      );
      lease = acquired.lease;
      if (lease == null) {
        await _recordFailedState(
          appDir,
          persistedState,
          endpointId: endpoint.fingerprint,
          error: acquired.error ?? 'Upload lock was not acquired',
          category: acquired.errorCategory,
          retryAfter: acquired.retryAfter,
        );
        return EngineSyncResult(
          success: false,
          error: acquired.error ?? 'Upload lock was not acquired',
          errorCategory: acquired.errorCategory,
          retryAfter: acquired.retryAfter,
        );
      }
      final heldLease = lease;

      // Begin persistent transaction journal for crash/kill recovery.
      final journalModules = <String, SyncModuleCheckpoint>{};
      activeJournal = SyncJournalEntry(
        transactionId: _idGenerator(),
        operationKind: SyncOperationKind.sync,
        endpointId: endpoint.fingerprint,
        configGeneration: startConfigGen,
        startedAt: _clock().toUtc(),
        updatedAt: _clock().toUtc(),
        lockClientId: heldLease.session.clientId,
        lockToken: heldLease.session.token,
        modules: journalModules,
      );
      await journalStore.writeJournal(appDir, activeJournal);
      await journalStore.appendDiagnostic(
        appDir,
        SyncDiagnosticEvent(
          timestamp: _clock().toUtc(),
          event: 'SyncStarted',
          generation: startConfigGen,
        ),
      );

      final errors = <String>[];
      var primaryErrorCategory = SyncErrorCategory.none;
      Duration? retryAfter;
      var hadUncertainWrite = false;
      var hadDataAnomaly = false;
      final pendingModules = <EnginePendingModule>[];
      final localForImages = <DataModule, String>{};
      final remoteForImages = <DataModule, String>{};
      final syncedModuleNames = Set<String>.of(persistedState.syncedModules);
      final disappearedSyncedModules = <String>[];

      void recordError(
        String message,
        SyncErrorCategory category, {
        Duration? retryDelay,
      }) {
        errors.add(message);
        if (primaryErrorCategory == SyncErrorCategory.none) {
          primaryErrorCategory = category;
        }
        if (retryDelay != null &&
            (retryAfter == null || retryDelay > retryAfter!)) {
          retryAfter = retryDelay;
        }
      }

      Future<void> saveCheckpoint(SyncModuleCheckpoint checkpoint) async {
        journalModules[checkpoint.fileName] = checkpoint;
        activeJournal = activeJournal!.copyWith(
          updatedAt: _clock().toUtc(),
          modules: Map<String, SyncModuleCheckpoint>.of(journalModules),
        );
        await journalStore.writeJournal(appDir, activeJournal!);
      }

      // Track modules whose remote disappeared when local+base existed so
      // multi-module remote disappearance can be caught before uploading.
      final pendingLocalOnlyUploads =
          <
            ({
              int index,
              DataModule module,
              String localRaw,
              String localHash,
              bool hadBase,
            })
          >[];

      for (var index = 0; index < modules.modules.length; index++) {
        checkCanContinue();
        final module = modules.modules[index];
        final name = module.fileName;
        _reportProgress(
          SyncPhase.downloadingData,
          detail: name,
          current: index + 1,
          total: modules.modules.length,
        );
        final localFile = File(p.join(appDir.path, name));
        var localExists = await localFile.exists();
        final remote = await client.download(name);
        checkCanContinue();

        if (remote.status == RemoteFileStatus.error) {
          final error = '$name: download failed: ${remote.error}';
          await saveCheckpoint(
            SyncModuleCheckpoint(
              moduleId: module.moduleId,
              fileName: name,
              phase: SyncModulePhase.failed,
              error: error,
            ),
          );
          if (failFastOnDownloadError) {
            await _recordFailedState(
              appDir,
              persistedState,
              endpointId: endpoint.fingerprint,
              error: error,
              category: remote.errorCategory,
              retryAfter: remote.retryAfter,
              syncedModules: syncedModuleNames,
            );
            return EngineSyncResult(
              success: false,
              error: error,
              errorCategory: remote.errorCategory,
              retryAfter: remote.retryAfter,
            );
          }
          recordError(
            error,
            remote.errorCategory,
            retryDelay: remote.retryAfter,
          );
          continue;
        }

        // Reconcile any leftover uncertainWrite / remoteCommitted from an
        // interrupted prior transaction on this endpoint.
        final priorCheckpoint =
            (priorJournal != null &&
                priorJournal.endpointId == endpoint.fingerprint &&
                priorJournal.operationKind != SyncOperationKind.forceUpload)
            ? priorJournal.modules[name]
            : null;
        if (priorCheckpoint != null &&
            (priorCheckpoint.phase == SyncModulePhase.uncertainWrite ||
                priorCheckpoint.phase == SyncModulePhase.remoteCommitted) &&
            remote.status == RemoteFileStatus.found &&
            priorCheckpoint.targetHash != null &&
            sha256Hex(remote.content!) == priorCheckpoint.targetHash) {
          await journalStore.appendDiagnostic(
            appDir,
            SyncDiagnosticEvent(
              timestamp: _clock().toUtc(),
              event: 'InterruptedWriteConfirmedOnRemote',
              moduleId: module.moduleId,
            ),
          );
          try {
            module.validate(remote.content!);
            await _saveBase(appDir, name, remote.content!);
            syncedModuleNames.add(name);
          } catch (_) {}
        }

        // Branch 1: local missing when download began.
        if (!localExists) {
          if (remote.status == RemoteFileStatus.notFound) {
            if (await _baseFileExists(appDir, name)) {
              await journalStore.appendDiagnostic(
                appDir,
                SyncDiagnosticEvent(
                  timestamp: _clock().toUtc(),
                  event: 'BothMissingWithStaleBase',
                  moduleId: module.moduleId,
                ),
              );
            }
            continue;
          }
          final remoteRaw = remote.content!;
          try {
            module.validate(remoteRaw);
          } catch (error) {
            final msg = '$name: remote content failed validation: $error';
            await saveCheckpoint(
              SyncModuleCheckpoint(
                moduleId: module.moduleId,
                fileName: name,
                phase: SyncModulePhase.failed,
                error: msg,
              ),
            );
            recordError(msg, SyncErrorCategory.invalidData);
            continue;
          }

          // P0-09: Re-check inside per-file write lock in case the user
          // created the local file while the remote download was in flight.
          var racedWithLocalCreate = false;
          await coordinator.runModuleWrite(name, () async {
            if (await localFile.exists()) {
              racedWithLocalCreate = true;
              return;
            }
            await atomicWriteString(localFile, remoteRaw);
          });
          if (!racedWithLocalCreate) {
            remoteForImages[module] = remoteRaw;
            await _saveBase(appDir, name, remoteRaw);
            localForImages[module] = remoteRaw;
            syncedModuleNames.add(name);
            _localDataChanged = true;
            await saveCheckpoint(
              SyncModuleCheckpoint(
                moduleId: module.moduleId,
                fileName: name,
                phase: SyncModulePhase.committed,
                remoteHash: sha256Hex(remoteRaw),
                targetHash: sha256Hex(remoteRaw),
                remoteEtag: WebDavClient.strongEtag(remote.etag),
              ),
            );
            continue;
          }
          // User created local file concurrently — fall through to merge!
          localExists = true;
        }

        final localRaw = await localFile.readAsString();
        try {
          module.validate(localRaw);
        } catch (error) {
          final msg = '$name: local content failed validation: $error';
          await saveCheckpoint(
            SyncModuleCheckpoint(
              moduleId: module.moduleId,
              fileName: name,
              phase: SyncModulePhase.failed,
              error: msg,
            ),
          );
          recordError(msg, SyncErrorCategory.invalidData);
          continue;
        }
        localForImages[module] = localRaw;

        // Branch 2: remote missing (HTTP 404).
        if (remote.status == RemoteFileStatus.notFound) {
          final hadBase = await _baseFileExists(appDir, name);
          final wasPreviouslySynced =
              hadBase && persistedState.syncedModules.contains(name);
          if (wasPreviouslySynced &&
              massDeletionPolicy.enabled &&
              massDeletionPolicy.protectMultiModuleDisappearance &&
              modules.modules.length >= 2) {
            disappearedSyncedModules.add(name);
            pendingLocalOnlyUploads.add((
              index: index,
              module: module,
              localRaw: localRaw,
              localHash: sha256Hex(localRaw),
              hadBase: hadBase,
            ));
            continue;
          }

          final uploaded = await _uploadModuleNew(
            client: client,
            appDir: appDir,
            lease: heldLease,
            module: module,
            index: index,
            localRaw: localRaw,
            saveCheckpoint: saveCheckpoint,
            token: token,
          );
          if (uploaded.error != null) {
            if (uploaded.uncertainWrite) hadUncertainWrite = true;
            recordError(
              '$name: force-upload failed: ${uploaded.error}',
              uploaded.errorCategory,
              retryDelay: uploaded.retryAfter,
            );
            continue;
          }
          await _saveBase(appDir, name, localRaw);
          syncedModuleNames.add(name);
          continue;
        }

        final remoteRaw = remote.content!;
        try {
          module.validate(remoteRaw);
        } catch (error) {
          final msg = '$name: remote content failed validation: $error';
          await saveCheckpoint(
            SyncModuleCheckpoint(
              moduleId: module.moduleId,
              fileName: name,
              phase: SyncModulePhase.failed,
              error: msg,
            ),
          );
          recordError(msg, SyncErrorCategory.invalidData);
          continue;
        }
        remoteForImages[module] = remoteRaw;

        // Branch 3: raw-equal fast path.
        if (localRaw == remoteRaw) {
          await _saveBase(appDir, name, localRaw);
          syncedModuleNames.add(name);
          await saveCheckpoint(
            SyncModuleCheckpoint(
              moduleId: module.moduleId,
              fileName: name,
              phase: SyncModulePhase.committed,
              localHash: sha256Hex(localRaw),
              remoteHash: sha256Hex(remoteRaw),
              targetHash: sha256Hex(localRaw),
              remoteEtag: WebDavClient.strongEtag(remote.etag),
            ),
          );
          continue;
        }

        // Branch 4: three-way merge.
        final baseRead = await _readBaseDetailed(
          appDir,
          name,
          module,
          previouslySynced: persistedState.syncedModules.contains(name),
        );
        if (baseRead.status == BaseSnapshotStatus.corrupted ||
            baseRead.status == BaseSnapshotStatus.readFailed) {
          hadDataAnomaly = true;
          final msg =
              '$name: local sync base is unreadable or corrupted; refusing unsafe merge (${baseRead.error})';
          await saveCheckpoint(
            SyncModuleCheckpoint(
              moduleId: module.moduleId,
              fileName: name,
              phase: SyncModulePhase.failed,
              error: msg,
            ),
          );
          await journalStore.appendDiagnostic(
            appDir,
            SyncDiagnosticEvent(
              timestamp: _clock().toUtc(),
              event: 'BaseSnapshotCorrupted',
              moduleId: module.moduleId,
              errorCategory: SyncErrorCategory.dataAnomaly,
            ),
          );
          recordError(msg, SyncErrorCategory.dataAnomaly);
          continue;
        }
        final baseRaw = baseRead.content;

        // P0-12: Mass deletion / sudden-empty remote protection.
        final anomaly = _checkMassDeletionAnomaly(
          module: module,
          baseRaw: baseRaw,
          localRaw: localRaw,
          remoteRaw: remoteRaw,
        );
        if (anomaly != null) {
          hadDataAnomaly = true;
          await _invokeRecoveryPoint(appDir, 'massDeletionAnomaly');
          await saveCheckpoint(
            SyncModuleCheckpoint(
              moduleId: module.moduleId,
              fileName: name,
              phase: SyncModulePhase.failed,
              localHash: sha256Hex(localRaw),
              remoteHash: sha256Hex(remoteRaw),
              baseHash: baseRaw == null ? null : sha256Hex(baseRaw),
              error: anomaly,
            ),
          );
          await journalStore.appendDiagnostic(
            appDir,
            SyncDiagnosticEvent(
              timestamp: _clock().toUtc(),
              event: 'MassDeletionBlocked',
              moduleId: module.moduleId,
              errorCategory: SyncErrorCategory.dataAnomaly,
              detail: anomaly,
            ),
          );
          recordError(anomaly, SyncErrorCategory.dataAnomaly);
          continue;
        }

        _reportProgress(
          SyncPhase.merging,
          detail: name,
          current: index + 1,
          total: modules.modules.length,
        );

        try {
          var currentRemote = remoteRaw;
          var currentRemoteEtag = WebDavClient.strongEtag(remote.etag);
          var currentLocal = localRaw;
          var remoteRetryAttempt = 0;

          while (true) {
            checkCanContinue();
            var outcome = await module.merge(
              localJson: currentLocal,
              remoteJson: currentRemote,
              baseJson: baseRaw,
              autoResolve: autoResolve,
            );

            // P0-09: Bounded re-merge loop catching concurrent local saves.
            var localAttempts = 0;
            String? finalMergedJson;
            while (outcome.conflicts.isEmpty) {
              checkCanContinue();
              final latestLocal = await localFile.readAsString();
              if (latestLocal != currentLocal) {
                localAttempts++;
                if (localAttempts > maxLocalRemergeAttempts) {
                  throw StateError(
                    'Local file changed continuously during sync; will retry',
                  );
                }
                currentLocal = latestLocal;
                localForImages[module] = currentLocal;
                outcome = await module.merge(
                  localJson: currentLocal,
                  remoteJson: currentRemote,
                  baseJson: baseRaw,
                  autoResolve: autoResolve,
                );
                continue;
              }

              var candidate = outcome.mergedJson!;
              final postMerge = module.postMergeTransform;
              if (postMerge != null) candidate = await postMerge(candidate);
              final preUpload = module.preUploadTransform;
              if (preUpload != null) {
                candidate = await preUpload(
                  ModuleUploadContext(
                    nextJson: candidate,
                    baseJson: baseRaw,
                    localJson: currentLocal,
                    remoteJson: currentRemote,
                    reason: ModuleWriteReason.merge,
                  ),
                );
              }

              // P0-10: Validate merged payload before touching disk or remote.
              module.validate(candidate);

              // Stage merged output before committing local file (P1-19).
              final stagedName = await journalStore.writeStagedPayload(
                appDir,
                name,
                candidate,
              );
              await saveCheckpoint(
                SyncModuleCheckpoint(
                  moduleId: module.moduleId,
                  fileName: name,
                  phase: SyncModulePhase.localStaged,
                  localHash: sha256Hex(currentLocal),
                  remoteHash: sha256Hex(currentRemote),
                  baseHash: baseRaw == null ? null : sha256Hex(baseRaw),
                  targetHash: sha256Hex(candidate),
                  remoteEtag: currentRemoteEtag,
                  stagedFileName: stagedName,
                ),
              );

              // Commit local atomically inside module write lock ONLY if the
              // local file still matches the snapshot we merged.
              var committedLocal = false;
              await coordinator.runModuleWrite(name, () async {
                final onDisk = await localFile.readAsString();
                if (onDisk != currentLocal) return;
                await atomicWriteString(localFile, candidate);
                committedLocal = true;
              });
              if (!committedLocal) {
                localAttempts++;
                if (localAttempts > maxLocalRemergeAttempts) {
                  throw StateError(
                    'Local file changed continuously during commit; will retry',
                  );
                }
                currentLocal = await localFile.readAsString();
                localForImages[module] = currentLocal;
                outcome = await module.merge(
                  localJson: currentLocal,
                  remoteJson: currentRemote,
                  baseJson: baseRaw,
                  autoResolve: autoResolve,
                );
                continue;
              }

              finalMergedJson = candidate;
              localForImages[module] = candidate;
              _localDataChanged = true;
              break;
            }

            if (outcome.conflicts.isNotEmpty) {
              pendingModules.add(
                EnginePendingModule(
                  module: module,
                  outcome: outcome,
                  localHash: sha256Hex(currentLocal),
                  remoteHash: sha256Hex(currentRemote),
                  baseHash: baseRaw == null ? null : sha256Hex(baseRaw),
                  remoteEtag: currentRemoteEtag,
                  endpointId: endpoint.fingerprint,
                  configGeneration: startConfigGen,
                ),
              );
              await saveCheckpoint(
                SyncModuleCheckpoint(
                  moduleId: module.moduleId,
                  fileName: name,
                  phase: SyncModulePhase.conflict,
                  localHash: sha256Hex(currentLocal),
                  remoteHash: sha256Hex(currentRemote),
                  baseHash: baseRaw == null ? null : sha256Hex(baseRaw),
                  remoteEtag: currentRemoteEtag,
                ),
              );
              break;
            }

            final mergedJson = finalMergedJson!;
            final targetHash = sha256Hex(mergedJson);
            final expectedRemoteHash = sha256Hex(currentRemote);
            _reportProgress(
              SyncPhase.uploadingData,
              detail: name,
              current: module.indexMergedUploadProgress ? index + 1 : 0,
              total: module.indexMergedUploadProgress
                  ? modules.modules.length
                  : 0,
            );
            await saveCheckpoint(
              SyncModuleCheckpoint(
                moduleId: module.moduleId,
                fileName: name,
                phase: SyncModulePhase.uploading,
                localHash: sha256Hex(currentLocal),
                remoteHash: expectedRemoteHash,
                baseHash: baseRaw == null ? null : sha256Hex(baseRaw),
                targetHash: targetHash,
                remoteEtag: currentRemoteEtag,
              ),
            );

            final uploaded = await _uploadWithSession(
              client,
              appDir,
              heldLease,
              name,
              mergedJson,
              remoteExisted: true,
              expectedRemoteEtag: currentRemoteEtag,
              expectedRemoteHash: expectedRemoteHash,
              token: token,
              onChunkingUnsupported: () => chunkingUnsupportedForSession = true,
              chunkingUnsupported: chunkingUnsupportedForSession,
              onMoveUnsupported: () => moveUnsupportedForSession = true,
              moveUnsupported: moveUnsupportedForSession,
              onUncertainWrite: () => saveCheckpoint(
                SyncModuleCheckpoint(
                  moduleId: module.moduleId,
                  fileName: name,
                  phase: SyncModulePhase.uncertainWrite,
                  localHash: sha256Hex(currentLocal),
                  remoteHash: expectedRemoteHash,
                  baseHash: baseRaw == null ? null : sha256Hex(baseRaw),
                  targetHash: targetHash,
                  remoteEtag: currentRemoteEtag,
                ),
              ),
            );

            // Conditional upload 412 -> re-download and re-merge (bounded).
            if (uploaded.is412 &&
                conditionalDataUploads &&
                remoteRetryAttempt < 1) {
              remoteRetryAttempt++;
              final refreshedRemote = await client.download(name);
              if (refreshedRemote.status == RemoteFileStatus.found &&
                  refreshedRemote.content != null) {
                module.validate(refreshedRemote.content!);
                currentRemote = refreshedRemote.content!;
                currentRemoteEtag = WebDavClient.strongEtag(
                  refreshedRemote.etag,
                );
                remoteForImages[module] = currentRemote;
                currentLocal = await localFile.readAsString();
                continue;
              }
            }

            if (uploaded.error != null) {
              if (uploaded.uncertainWrite) hadUncertainWrite = true;
              await saveCheckpoint(
                SyncModuleCheckpoint(
                  moduleId: module.moduleId,
                  fileName: name,
                  phase: uploaded.uncertainWrite
                      ? SyncModulePhase.uncertainWrite
                      : SyncModulePhase.failed,
                  localHash: sha256Hex(currentLocal),
                  remoteHash: expectedRemoteHash,
                  baseHash: baseRaw == null ? null : sha256Hex(baseRaw),
                  targetHash: targetHash,
                  remoteEtag: currentRemoteEtag,
                  error: uploaded.error,
                ),
              );
              recordError(
                '$name: force-upload failed: ${uploaded.error}',
                uploaded.errorCategory,
                retryDelay: uploaded.retryAfter,
              );
              break;
            }

            await saveCheckpoint(
              SyncModuleCheckpoint(
                moduleId: module.moduleId,
                fileName: name,
                phase: SyncModulePhase.remoteCommitted,
                localHash: sha256Hex(currentLocal),
                remoteHash: expectedRemoteHash,
                baseHash: baseRaw == null ? null : sha256Hex(baseRaw),
                targetHash: targetHash,
                remoteEtag: WebDavClient.strongEtag(uploaded.etag),
              ),
            );
            await _saveBase(appDir, name, mergedJson);
            syncedModuleNames.add(name);
            await saveCheckpoint(
              SyncModuleCheckpoint(
                moduleId: module.moduleId,
                fileName: name,
                phase: SyncModulePhase.committed,
                localHash: targetHash,
                remoteHash: targetHash,
                baseHash: targetHash,
                targetHash: targetHash,
                remoteEtag: WebDavClient.strongEtag(uploaded.etag),
              ),
            );
            break;
          }
        } catch (error) {
          if (error is SyncCancelledException) rethrow;
          await saveCheckpoint(
            SyncModuleCheckpoint(
              moduleId: module.moduleId,
              fileName: name,
              phase: SyncModulePhase.failed,
              error: '$error',
            ),
          );
          recordError('$name: $error', SyncErrorCategory.invalidData);
        }
      }

      // Resolve deferred local-only uploads after checking for multi-module
      // remote disappearance (P2-08 / P0-12).
      if (pendingLocalOnlyUploads.isNotEmpty) {
        if (disappearedSyncedModules.length >= 2) {
          hadDataAnomaly = true;
          final msg =
              'Remote files disappeared unexpectedly (${disappearedSyncedModules.join(', ')}); sync paused to prevent overwriting an unmounted or empty remote directory';
          await journalStore.appendDiagnostic(
            appDir,
            SyncDiagnosticEvent(
              timestamp: _clock().toUtc(),
              event: 'RemoteCollectionDisappearanceBlocked',
              errorCategory: SyncErrorCategory.dataAnomaly,
              detail: 'count=${disappearedSyncedModules.length}',
            ),
          );
          recordError(msg, SyncErrorCategory.dataAnomaly);
        } else {
          for (final item in pendingLocalOnlyUploads) {
            checkCanContinue();
            final uploaded = await _uploadModuleNew(
              client: client,
              appDir: appDir,
              lease: heldLease,
              module: item.module,
              index: item.index,
              localRaw: item.localRaw,
              saveCheckpoint: saveCheckpoint,
              token: token,
            );
            if (uploaded.error != null) {
              if (uploaded.uncertainWrite) hadUncertainWrite = true;
              recordError(
                '${item.module.fileName}: force-upload failed: ${uploaded.error}',
                uploaded.errorCategory,
                retryDelay: uploaded.retryAfter,
              );
              continue;
            }
            await _saveBase(appDir, item.module.fileName, item.localRaw);
            syncedModuleNames.add(item.module.fileName);
          }
        }
      }

      final references = _collectReferencedImages(
        localForImages,
        remoteForImages,
      );
      final imageSync = await _syncImages(
        client,
        appDir,
        heldLease,
        references,
        token: token,
      );

      // Persist pending conflicts summary so conflicts survive app restarts.
      await journalStore.writePendingConflicts(appDir, [
        for (final pm in pendingModules)
          PersistedPendingConflict(
            moduleId: pm.module.moduleId,
            fileName: pm.module.fileName,
            conflictIds: pm.outcome.conflicts
                .map((c) => c.resolutionKey)
                .toList(),
            localHash: pm.localHash ?? '',
            remoteHash: pm.remoteHash ?? '',
            baseHash: pm.baseHash,
            detectedAt: _clock().toUtc(),
          ),
      ]);

      final nowUtc = _clock().toUtc();
      final error = errors.isEmpty ? null : errors.join('; ');
      final hasPendingConflicts = pendingModules.isNotEmpty;
      final health = hadDataAnomaly
          ? SyncHealthState.dataAnomaly
          : hadUncertainWrite
          ? SyncHealthState.reconcilingUncertainWrite
          : hasPendingConflicts
          ? SyncHealthState.pendingConflicts
          : errors.isNotEmpty
          ? _healthForError(primaryErrorCategory)
          : imageSync.warnings.isNotEmpty
          ? SyncHealthState.partialSuccess
          : SyncHealthState.synced;

      await journalStore.writeState(
        appDir,
        persistedState.copyWith(
          endpointId: endpoint.fingerprint,
          syncedModules: syncedModuleNames,
          lastAttemptAt: nowUtc,
          lastConnectedAt: nowUtc,
          lastDataSyncAt: errors.isEmpty && !hasPendingConflicts
              ? nowUtc
              : persistedState.lastDataSyncAt,
          lastImageSyncAt:
              errors.isEmpty &&
                  !hasPendingConflicts &&
                  imageSync.warnings.isEmpty
              ? nowUtc
              : persistedState.lastImageSyncAt,
          lastFailureAt: errors.isNotEmpty || hasPendingConflicts
              ? nowUtc
              : persistedState.lastFailureAt,
          lastError: error,
          clearLastError: error == null,
          lastErrorCategory: error == null
              ? SyncErrorCategory.none
              : primaryErrorCategory,
          hasPendingConflicts: hasPendingConflicts,
          hasUncertainWrites: hadUncertainWrite,
          pendingImageUploads: imageSync.failedUploads,
          pendingImageDownloads: imageSync.failedDownloads,
          healthState: health,
        ),
      );

      if (errors.isEmpty && !hadUncertainWrite && !hasPendingConflicts) {
        await journalStore.clearJournal(appDir);
      } else {
        final updatedJournal = activeJournal!.copyWith(
          updatedAt: nowUtc,
          pendingImageUploads: imageSync.failedUploads,
          pendingImageDownloads: imageSync.failedDownloads,
        );
        activeJournal = updatedJournal;
        await journalStore.writeJournal(appDir, updatedJournal);
      }

      await journalStore.appendDiagnostic(
        appDir,
        SyncDiagnosticEvent(
          timestamp: nowUtc,
          event: errors.isEmpty ? 'SyncCompleted' : 'SyncFinishedWithErrors',
          generation: startConfigGen,
          errorCategory: error == null ? null : primaryErrorCategory,
          detail:
              'conflicts=${pendingModules.length},warnings=${imageSync.warnings.length}',
        ),
      );

      return EngineSyncResult(
        success: errors.isEmpty,
        error: error,
        pending: pendingModules.isEmpty
            ? null
            : EnginePendingSync(pendingModules),
        warnings: imageSync.warnings,
        errorCategory: error == null
            ? SyncErrorCategory.none
            : primaryErrorCategory,
        retryAfter: retryAfter,
        hasUncertainWrites: hadUncertainWrite,
        hasDataAnomaly: hadDataAnomaly,
      );
    } on SyncCancelledException catch (error) {
      await journalStore.appendDiagnostic(
        appDir,
        SyncDiagnosticEvent(
          timestamp: _clock().toUtc(),
          event: 'SyncCancelled',
          generation: startConfigGen,
          errorCategory: SyncErrorCategory.cancelled,
        ),
      );
      return EngineSyncResult(
        success: false,
        error: '$error',
        errorCategory: SyncErrorCategory.cancelled,
      );
    } catch (error, stackTrace) {
      final category = classifyNetworkError(error);
      await journalStore.appendDiagnostic(
        appDir,
        SyncDiagnosticEvent(
          timestamp: _clock().toUtc(),
          event: 'SyncFailedException',
          generation: startConfigGen,
          errorCategory: category,
        ),
      );
      return EngineSyncResult(
        success: false,
        error: '$error\n$stackTrace',
        errorCategory: category,
      );
    } finally {
      await _releaseUploadSession(
        client,
        appDir: appDir,
        lease: lease,
        activeJournal: activeJournal,
      );
      client.close();
    }
  }

  /// Purpose: Upload a brand-new module file when the remote returned 404.
  /// Inputs: Transport/session context, [module], [index], [localRaw],
  /// [saveCheckpoint], [token].
  /// Returns: [UploadResult].
  /// Side effects: Updates progress, checkpoints, and uploads the new file.
  /// Notes: Internal helper.
  Future<UploadResult> _uploadModuleNew({
    required WebDavClient client,
    required Directory appDir,
    required _ActiveLease lease,
    required DataModule module,
    required int index,
    required String localRaw,
    required Future<void> Function(SyncModuleCheckpoint) saveCheckpoint,
    required SyncCancellationToken token,
  }) async {
    final name = module.fileName;
    final hash = sha256Hex(localRaw);
    _reportProgress(
      SyncPhase.uploadingData,
      detail: name,
      current: index + 1,
      total: modules.modules.length,
    );
    await saveCheckpoint(
      SyncModuleCheckpoint(
        moduleId: module.moduleId,
        fileName: name,
        phase: SyncModulePhase.uploading,
        localHash: hash,
        targetHash: hash,
      ),
    );
    final uploaded = await _uploadWithSession(
      client,
      appDir,
      lease,
      name,
      localRaw,
      remoteExisted: false,
      expectedRemoteEtag: null,
      expectedRemoteHash: null,
      token: token,
      onUncertainWrite: () => saveCheckpoint(
        SyncModuleCheckpoint(
          moduleId: module.moduleId,
          fileName: name,
          phase: SyncModulePhase.uncertainWrite,
          localHash: hash,
          targetHash: hash,
        ),
      ),
    );
    if (uploaded.error != null) {
      await saveCheckpoint(
        SyncModuleCheckpoint(
          moduleId: module.moduleId,
          fileName: name,
          phase: uploaded.uncertainWrite
              ? SyncModulePhase.uncertainWrite
              : SyncModulePhase.failed,
          localHash: hash,
          targetHash: hash,
          error: uploaded.error,
        ),
      );
      return uploaded;
    }
    await saveCheckpoint(
      SyncModuleCheckpoint(
        moduleId: module.moduleId,
        fileName: name,
        phase: SyncModulePhase.committed,
        localHash: hash,
        remoteHash: hash,
        baseHash: hash,
        targetHash: hash,
        remoteEtag: WebDavClient.strongEtag(uploaded.etag),
      ),
    );
    return uploaded;
  }

  /// Purpose: Execute conflict finalization under exclusive directory
  /// coordination and a freshly acquired remote `.lock`.
  /// Inputs: [config], [appDir], [coordinator], [token], [pending],
  /// [resolutionsByModule].
  /// Returns: True when all pending modules finalized cleanly.
  /// Side effects: Re-verifies remote/local snapshots, re-merges when either
  /// side changed during conflict review, writes local files, uploads, updates
  /// bases, and clears persisted pending conflicts.
  /// Notes: Internal helper.
  Future<bool> _finalizePendingSyncLocked(
    WebDAVConfig config, {
    required Directory appDir,
    required SyncOperationCoordinator coordinator,
    required SyncCancellationToken token,
    required EnginePendingSync pending,
    required Map<String, Map<String, Object?>> resolutionsByModule,
  }) async {
    final client = _buildClient(config, token);
    final startConfigGen = coordinator.configGeneration;
    final endpoint = SyncEndpointIdentity.fromConfig(
      config,
      defaultRemotePath: defaultRemotePath,
    );
    _ActiveLease? lease;
    var chunkingUnsupportedForSession = false;
    var moveUnsupportedForSession = false;

    try {
      // Reject finalizing conflicts captured for a different endpoint or epoch.
      for (final pm in pending.modules) {
        if (pm.endpointId != null && pm.endpointId != endpoint.fingerprint) {
          return false;
        }
        if (pm.configGeneration != null &&
            pm.configGeneration != startConfigGen) {
          return false;
        }
      }

      await _invokeRecoveryPoint(appDir, 'conflictFinalize');

      final clientId = await _loadClientId(appDir);
      final prepared = await _prepareInterruptedUpload(
        client,
        appDir,
        clientId,
      );
      if (prepared.error != null) return false;

      final acquired = await _acquireUploadSession(
        client,
        appDir,
        clientId,
        resumeToken: prepared.resumeToken,
      );
      lease = acquired.lease;
      if (lease == null) return false;
      final heldLease = lease;

      var allSucceeded = true;
      final remainingPersisted = <PersistedPendingConflict>[];
      final persistedState = await journalStore.readState(appDir);
      final syncedModuleNames = Set<String>.of(persistedState.syncedModules);

      for (final pendingModule in pending.modules) {
        token.throwIfCancelled();
        if (coordinator.configGeneration != startConfigGen || heldLease.lost) {
          allSucceeded = false;
          break;
        }
        final module = pendingModule.module;
        final choices = resolutionsByModule[module.moduleId] ?? const {};
        final succeeded = await _finalizeModule(
          client,
          appDir,
          coordinator,
          heldLease,
          pendingModule,
          choices,
          token: token,
          chunkingUnsupported: chunkingUnsupportedForSession,
          onChunkingUnsupported: () => chunkingUnsupportedForSession = true,
          moveUnsupported: moveUnsupportedForSession,
          onMoveUnsupported: () => moveUnsupportedForSession = true,
        );
        if (succeeded) {
          syncedModuleNames.add(module.fileName);
        } else {
          allSucceeded = false;
          remainingPersisted.add(
            PersistedPendingConflict(
              moduleId: module.moduleId,
              fileName: module.fileName,
              conflictIds: pendingModule.outcome.conflicts
                  .map((c) => c.resolutionKey)
                  .toList(),
              localHash: pendingModule.localHash ?? '',
              remoteHash: pendingModule.remoteHash ?? '',
              baseHash: pendingModule.baseHash,
              detectedAt: _clock().toUtc(),
            ),
          );
        }
      }

      await journalStore.writePendingConflicts(appDir, remainingPersisted);
      final nowUtc = _clock().toUtc();
      await journalStore.writeState(
        appDir,
        persistedState.copyWith(
          endpointId: endpoint.fingerprint,
          syncedModules: syncedModuleNames,
          lastAttemptAt: nowUtc,
          lastConnectedAt: nowUtc,
          lastDataSyncAt: allSucceeded ? nowUtc : persistedState.lastDataSyncAt,
          hasPendingConflicts: remainingPersisted.isNotEmpty,
          clearLastError: allSucceeded,
          healthState: allSucceeded
              ? SyncHealthState.synced
              : SyncHealthState.pendingConflicts,
        ),
      );
      if (allSucceeded) {
        await journalStore.clearJournal(appDir);
      }
      return allSucceeded;
    } catch (_) {
      return false;
    } finally {
      await _releaseUploadSession(client, appDir: appDir, lease: lease);
      client.close();
    }
  }

  /// Purpose: Execute force upload while holding exclusive coordination and a
  /// remote upload lock.
  /// Inputs: [config], [appDir], [coordinator], [token].
  /// Returns: [EngineSyncResult].
  /// Side effects: Validates all local modules before uploading, creates an
  /// optional recovery point, uploads modules and images, and saves bases.
  /// Notes: Internal helper.
  Future<EngineSyncResult> _forceUploadLocked(
    WebDAVConfig config, {
    required Directory appDir,
    required SyncOperationCoordinator coordinator,
    required SyncCancellationToken token,
  }) async {
    final client = _buildClient(config, token);
    final startConfigGen = coordinator.configGeneration;
    final endpoint = SyncEndpointIdentity.fromConfig(
      config,
      defaultRemotePath: defaultRemotePath,
    );
    _ActiveLease? lease;
    SyncJournalEntry? activeJournal;
    var chunkingUnsupportedForSession = false;
    var moveUnsupportedForSession = false;

    try {
      await journalStore.ensureEndpointNamespace(
        appDir,
        endpoint,
        modules.modules.map((m) => m.fileName),
      );

      // P0-10: Read and validate every existing local module BEFORE writing
      // anything remotely.
      final localPayloads = <DataModule, String>{};
      for (final module in modules.modules) {
        final file = File(p.join(appDir.path, module.fileName));
        if (!await file.exists()) continue;
        final localRaw = await file.readAsString();
        try {
          module.validate(localRaw);
        } catch (error) {
          return EngineSyncResult(
            success: false,
            error:
                '${module.fileName}: local content failed validation: $error',
            errorCategory: SyncErrorCategory.invalidData,
          );
        }
        localPayloads[module] = localRaw;
      }

      await _invokeRecoveryPoint(appDir, 'forceUpload');
      await client.ensureRemoteDir();
      token.throwIfCancelled();

      final clientId = await _loadClientId(appDir);
      final prepared = await _prepareInterruptedUpload(
        client,
        appDir,
        clientId,
      );
      if (prepared.error != null) {
        return EngineSyncResult(
          success: false,
          error: prepared.error,
          errorCategory: prepared.errorCategory,
          retryAfter: prepared.retryAfter,
        );
      }

      final acquired = await _acquireUploadSession(
        client,
        appDir,
        clientId,
        resumeToken: prepared.resumeToken,
      );
      lease = acquired.lease;
      if (lease == null) {
        return EngineSyncResult(
          success: false,
          error: acquired.error ?? 'Upload lock was not acquired',
          errorCategory: acquired.errorCategory,
          retryAfter: acquired.retryAfter,
        );
      }
      final heldLease = lease;

      activeJournal = SyncJournalEntry(
        transactionId: _idGenerator(),
        operationKind: SyncOperationKind.forceUpload,
        endpointId: endpoint.fingerprint,
        configGeneration: startConfigGen,
        startedAt: _clock().toUtc(),
        updatedAt: _clock().toUtc(),
        lockClientId: heldLease.session.clientId,
        lockToken: heldLease.session.token,
      );
      await journalStore.writeJournal(appDir, activeJournal);

      final persistedState = await journalStore.readState(appDir);
      final syncedModuleNames = Set<String>.of(persistedState.syncedModules);
      final localForImages = <DataModule, String>{};

      for (var index = 0; index < modules.modules.length; index++) {
        token.throwIfCancelled();
        if (coordinator.configGeneration != startConfigGen || heldLease.lost) {
          return const EngineSyncResult(
            success: false,
            error: 'Force upload aborted due to lock loss or config change',
            errorCategory: SyncErrorCategory.cancelled,
          );
        }
        final module = modules.modules[index];
        final localRaw = localPayloads[module];
        if (localRaw == null) continue;
        localForImages[module] = localRaw;
        _reportProgress(
          SyncPhase.uploadingData,
          detail: module.fileName,
          current: index + 1,
          total: modules.modules.length,
        );
        final uploaded = await _uploadWithSession(
          client,
          appDir,
          heldLease,
          module.fileName,
          localRaw,
          remoteExisted: true,
          expectedRemoteEtag: null,
          expectedRemoteHash: null,
          token: token,
          allowConditional: false,
          chunkingUnsupported: chunkingUnsupportedForSession,
          onChunkingUnsupported: () => chunkingUnsupportedForSession = true,
          moveUnsupported: moveUnsupportedForSession,
          onMoveUnsupported: () => moveUnsupportedForSession = true,
        );
        if (uploaded.error != null) {
          return EngineSyncResult(
            success: false,
            error:
                'Failed to force-upload ${module.fileName}: ${uploaded.error}',
            errorCategory: uploaded.errorCategory,
            retryAfter: uploaded.retryAfter,
            hasUncertainWrites: uploaded.uncertainWrite,
          );
        }
        await _saveBase(appDir, module.fileName, localRaw);
        syncedModuleNames.add(module.fileName);
      }

      final warnings = await _forceUploadImages(
        client,
        appDir,
        heldLease,
        _collectReferencedImages(localForImages, const {}),
        token: token,
      );
      await journalStore.writePendingConflicts(appDir, const []);
      await journalStore.clearJournal(appDir);
      final nowUtc = _clock().toUtc();
      await journalStore.writeState(
        appDir,
        persistedState.copyWith(
          endpointId: endpoint.fingerprint,
          syncedModules: syncedModuleNames,
          lastAttemptAt: nowUtc,
          lastConnectedAt: nowUtc,
          lastDataSyncAt: nowUtc,
          lastImageSyncAt: warnings.isEmpty
              ? nowUtc
              : persistedState.lastImageSyncAt,
          clearLastError: true,
          lastErrorCategory: SyncErrorCategory.none,
          hasPendingConflicts: false,
          hasUncertainWrites: false,
          healthState: warnings.isEmpty
              ? SyncHealthState.synced
              : SyncHealthState.partialSuccess,
        ),
      );
      return EngineSyncResult(success: true, warnings: warnings);
    } catch (error) {
      return EngineSyncResult(
        success: false,
        error: '$error',
        errorCategory: classifyNetworkError(error),
      );
    } finally {
      await _releaseUploadSession(
        client,
        appDir: appDir,
        lease: lease,
        activeJournal: activeJournal,
      );
      client.close();
    }
  }

  /// Purpose: Execute lock-free two-phase force download (download and validate
  /// every remote module before overwriting any local file, with rollback if a
  /// disk write fails midway).
  /// Inputs: [config], [appDir], [coordinator], [token].
  /// Returns: [EngineSyncResult].
  /// Side effects: Atomically replaces validated local data files and bases,
  /// downloads referenced images, and clears stale conflict/journal state.
  /// Notes: Internal helper.
  Future<EngineSyncResult> _forceDownloadLocked(
    WebDAVConfig config, {
    required Directory appDir,
    required SyncOperationCoordinator coordinator,
    required SyncCancellationToken token,
  }) async {
    final client = _buildClient(config, token);
    final endpoint = SyncEndpointIdentity.fromConfig(
      config,
      defaultRemotePath: defaultRemotePath,
    );
    try {
      await journalStore.ensureEndpointNamespace(
        appDir,
        endpoint,
        modules.modules.map((m) => m.fileName),
      );

      final warnings = <String>[];
      final validatedDownloads = <DataModule, String>{};

      // Phase 1: download and validate ALL modules before writing any file.
      for (var index = 0; index < modules.modules.length; index++) {
        token.throwIfCancelled();
        final module = modules.modules[index];
        final name = module.fileName;
        _reportProgress(
          SyncPhase.downloadingData,
          detail: name,
          current: index + 1,
          total: modules.modules.length,
        );
        final remote = await client.download(name);
        if (remote.status == RemoteFileStatus.error) {
          return EngineSyncResult(
            success: false,
            error: 'Failed to download $name from remote: ${remote.error}',
            warnings: warnings,
            errorCategory: remote.errorCategory,
            retryAfter: remote.retryAfter,
          );
        }
        if (remote.status == RemoteFileStatus.notFound) {
          warnings.add('$name: not found on remote; local file kept');
          continue;
        }
        final remoteRaw = remote.content!;
        try {
          jsonDecode(remoteRaw);
        } catch (_) {
          return EngineSyncResult(
            success: false,
            error: '$name: remote content is not valid JSON',
            warnings: warnings,
            errorCategory: SyncErrorCategory.invalidData,
          );
        }
        try {
          module.validate(remoteRaw);
        } catch (error) {
          return EngineSyncResult(
            success: false,
            error: '$name: remote content failed validation: $error',
            warnings: warnings,
            errorCategory: SyncErrorCategory.invalidData,
          );
        }
        validatedDownloads[module] = remoteRaw;
      }

      // Phase 2: create optional recovery point, snapshot existing local files
      // for rollback, then commit atomically.
      if (validatedDownloads.isNotEmpty) {
        await _invokeRecoveryPoint(appDir, 'forceDownload');
      }
      final rollbackSnapshots = <String, String?>{};
      final writtenFiles = <String>[];
      final persistedState = await journalStore.readState(appDir);
      final syncedModuleNames = Set<String>.of(persistedState.syncedModules);

      try {
        for (final entry in validatedDownloads.entries) {
          token.throwIfCancelled();
          final name = entry.key.fileName;
          final file = File(p.join(appDir.path, name));
          await coordinator.runModuleWrite(name, () async {
            rollbackSnapshots[name] = await file.exists()
                ? await file.readAsString()
                : null;
            await atomicWriteString(file, entry.value);
          });
          writtenFiles.add(name);
          await _saveBase(appDir, name, entry.value);
          syncedModuleNames.add(name);
          _localDataChanged = true;
        }
      } catch (error) {
        // Best-effort rollback of files written during this partial commit.
        for (final name in writtenFiles.reversed) {
          try {
            final file = File(p.join(appDir.path, name));
            final prev = rollbackSnapshots[name];
            if (prev != null) {
              await atomicWriteString(file, prev);
            } else if (await file.exists()) {
              await file.delete();
            }
          } catch (_) {}
        }
        rethrow;
      }

      warnings.addAll(
        await _forceDownloadImages(
          client,
          appDir,
          _collectReferencedImages(const {}, validatedDownloads),
          token: token,
        ),
      );
      await journalStore.writePendingConflicts(appDir, const []);
      await journalStore.clearJournal(appDir);
      final nowUtc = _clock().toUtc();
      await journalStore.writeState(
        appDir,
        persistedState.copyWith(
          endpointId: endpoint.fingerprint,
          syncedModules: syncedModuleNames,
          lastAttemptAt: nowUtc,
          lastConnectedAt: nowUtc,
          lastDataSyncAt: nowUtc,
          lastImageSyncAt: warnings.isEmpty
              ? nowUtc
              : persistedState.lastImageSyncAt,
          clearLastError: true,
          lastErrorCategory: SyncErrorCategory.none,
          hasPendingConflicts: false,
          hasUncertainWrites: false,
          healthState: warnings.isEmpty
              ? SyncHealthState.synced
              : SyncHealthState.partialSuccess,
        ),
      );
      return EngineSyncResult(success: true, warnings: warnings);
    } catch (error) {
      return EngineSyncResult(
        success: false,
        error: '$error',
        errorCategory: classifyNetworkError(error),
      );
    } finally {
      client.close();
    }
  }

  /// Purpose: Finalize one pending module under a held remote lock, detecting
  /// concurrent local or remote edits made while the conflict dialog was open
  /// and safely re-merging when possible.
  /// Inputs: Transport/coordinator/lease context, [pendingModule], user
  /// [choices], cancellation [token], and upload capability flags.
  /// Returns: True when local write, upload, and base save all succeeded.
  /// Side effects: Re-downloads remote, may re-merge, validates, writes local
  /// atomically, uploads, and saves the base snapshot.
  /// Notes: Internal helper.
  Future<bool> _finalizeModule(
    WebDavClient client,
    Directory appDir,
    SyncOperationCoordinator coordinator,
    _ActiveLease lease,
    EnginePendingModule pendingModule,
    Map<String, Object?> choices, {
    required SyncCancellationToken token,
    required bool chunkingUnsupported,
    required void Function() onChunkingUnsupported,
    required bool moveUnsupported,
    required void Function() onMoveUnsupported,
  }) async {
    final module = pendingModule.module;
    final file = File(p.join(appDir.path, module.fileName));
    final localRaw = await file.exists() ? await file.readAsString() : null;
    final remote = await client.download(module.fileName);
    if (remote.status == RemoteFileStatus.error) return false;
    final remoteRaw = remote.status == RemoteFileStatus.found
        ? remote.content
        : null;
    final remoteEtag = WebDavClient.strongEtag(remote.etag);

    // P0-04: Detect whether local or remote changed after the conflict dialog
    // was opened. When snapshots were captured, re-merge so unseen edits on
    // other records survive and changed conflicts re-prompt instead of being
    // silently overwritten.
    final localChangedSinceConflict =
        pendingModule.localHash != null &&
        (localRaw == null || sha256Hex(localRaw) != pendingModule.localHash);
    final remoteChangedSinceConflict =
        pendingModule.remoteHash != null &&
        (remoteRaw == null || sha256Hex(remoteRaw) != pendingModule.remoteHash);

    String resolvedJson;
    if (!localChangedSinceConflict && !remoteChangedSinceConflict) {
      resolvedJson = await pendingModule.outcome.resolve(choices);
    } else {
      if (localRaw == null || remoteRaw == null) {
        return false;
      }
      final baseRead = await _readBaseDetailed(appDir, module.fileName, module);
      if (baseRead.status == BaseSnapshotStatus.corrupted ||
          baseRead.status == BaseSnapshotStatus.readFailed) {
        return false;
      }
      final freshOutcome = await module.merge(
        localJson: localRaw,
        remoteJson: remoteRaw,
        baseJson: baseRead.content,
        autoResolve: false,
      );
      if (freshOutcome.conflicts.isEmpty) {
        resolvedJson = freshOutcome.mergedJson!;
      } else {
        final originalByKey = {
          for (final conflict in pendingModule.outcome.conflicts)
            conflict.resolutionKey: conflict,
        };
        for (final freshConflict in freshOutcome.conflicts) {
          final original = originalByKey[freshConflict.resolutionKey];
          if (original == null) {
            // Brand-new unseen conflict appeared -> abort so UI re-prompts.
            return false;
          }
          if (!_conflictPayloadsMatch(original, freshConflict)) {
            // The conflicting record itself changed again -> abort to re-prompt.
            return false;
          }
          if (!choices.containsKey(freshConflict.resolutionKey) ||
              choices[freshConflict.resolutionKey] == null) {
            return false;
          }
        }
        resolvedJson = await freshOutcome.resolve(choices);
      }
    }

    final postMerge = module.postMergeTransform;
    if (postMerge != null) resolvedJson = await postMerge(resolvedJson);

    final preUpload = module.preUploadTransform;
    var finalJson = resolvedJson;
    if (preUpload != null) {
      finalJson = await preUpload(
        ModuleUploadContext(
          nextJson: finalJson,
          baseJson: null,
          localJson: localRaw,
          remoteJson: remoteRaw,
          reason: ModuleWriteReason.finalize,
        ),
      );
    }

    // P0-10: Validate finalized output before modifying disk or remote.
    module.validate(finalJson);

    // P0-09: Verify local disk did not change during resolution/transforms.
    var wroteLocal = false;
    await coordinator.runModuleWrite(module.fileName, () async {
      final currentOnDisk = await file.exists()
          ? await file.readAsString()
          : null;
      if (currentOnDisk != localRaw) return;
      await atomicWriteString(file, finalJson);
      wroteLocal = true;
    });
    if (!wroteLocal) return false;
    _localDataChanged = true;

    final uploaded = await _uploadWithSession(
      client,
      appDir,
      lease,
      module.fileName,
      finalJson,
      remoteExisted: remote.status == RemoteFileStatus.found,
      expectedRemoteEtag: remoteEtag,
      expectedRemoteHash: remoteRaw == null ? null : sha256Hex(remoteRaw),
      token: token,
      chunkingUnsupported: chunkingUnsupported,
      onChunkingUnsupported: onChunkingUnsupported,
      moveUnsupported: moveUnsupported,
      onMoveUnsupported: onMoveUnsupported,
    );
    if (uploaded.error != null) return false;
    await _saveBase(appDir, module.fileName, finalJson);
    return true;
  }

  /// Purpose: Compare two [ModuleConflict] snapshots to check whether the user
  /// reviewed the exact same local and remote conflict payloads.
  /// Inputs: [original] and [fresh].
  /// Returns: True when both sides still serialize or compare equal.
  /// Side effects: None.
  /// Notes: Internal helper for safe conflict re-merge during finalization.
  bool _conflictPayloadsMatch(ModuleConflict original, ModuleConflict fresh) {
    return _recordObjectsEqual(original.localRecord, fresh.localRecord) &&
        _recordObjectsEqual(original.remoteRecord, fresh.remoteRecord);
  }

  /// Purpose: Best-effort structural equality check for opaque app record
  /// objects during conflict re-verification.
  /// Inputs: [a] and [b].
  /// Returns: True when equal by `==` or canonical `toJson()`.
  /// Side effects: None.
  /// Notes: Internal helper.
  bool _recordObjectsEqual(Object a, Object b) {
    if (a == b) return true;
    try {
      final dynamic da = a;
      final dynamic db = b;
      final ja = da.toJson();
      final jb = db.toJson();
      return canonicalJsonEncode(ja) == canonicalJsonEncode(jb);
    } catch (_) {
      return false;
    }
  }

  /// Purpose: Evaluate whether a remote payload triggers the mass-deletion or
  /// sudden-empty protection guardrail.
  /// Inputs: [module], [baseRaw], [localRaw], [remoteRaw].
  /// Returns: Descriptive anomaly message if blocked, else null.
  /// Side effects: None.
  /// Notes: Only blocks remote-driven collapses where local still holds records.
  String? _checkMassDeletionAnomaly({
    required DataModule module,
    required String? baseRaw,
    required String localRaw,
    required String remoteRaw,
  }) {
    if (!massDeletionPolicy.enabled || baseRaw == null) return null;
    final baseCount = _countModuleRecords(module, baseRaw);
    final localCount = _countModuleRecords(module, localRaw);
    final remoteCount = _countModuleRecords(module, remoteRaw);
    if (baseCount == null || localCount == null || remoteCount == null) {
      return null;
    }
    if (baseCount < massDeletionPolicy.minBaseRecords) return null;
    // If local itself already removed most records, this is an intentional local
    // deletion rather than an abnormal remote wipe.
    if (localCount < massDeletionPolicy.minBaseRecords) return null;
    if (remoteCount >= baseCount) return null;

    final removed = baseCount - remoteCount;
    final ratio = removed / baseCount;
    final suddenEmpty = remoteCount == 0;
    final massiveDrop =
        removed >= massDeletionPolicy.minRemovedRecords &&
        ratio >= massDeletionPolicy.maxDeletionRatio;
    if (!suddenEmpty && !massiveDrop) return null;

    final pct = (ratio * 100).round();
    return '${module.fileName}: abnormal remote deletion blocked '
        '($baseCount -> $remoteCount records, -$pct%); verify remote data or '
        'use force upload/download';
  }

  /// Purpose: Count domain records in a module JSON payload using the module's
  /// optional [DataModule.recordCount] callback or a generic JSON list heuristic.
  /// Inputs: [module] and [rawJson].
  /// Returns: Record count or null when not countable.
  /// Side effects: None.
  /// Notes: Internal helper.
  int? _countModuleRecords(DataModule module, String rawJson) {
    final custom = module.recordCount;
    if (custom != null) {
      try {
        return custom(rawJson);
      } catch (_) {
        return null;
      }
    }
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is List) return decoded.length;
      if (decoded is Map) {
        var foundList = false;
        var total = 0;
        for (final value in decoded.values) {
          if (value is List) {
            if (value.isEmpty || value.first is Map) {
              foundList = true;
              total += value.length;
            }
          }
        }
        return foundList ? total : null;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Purpose: Collect referenced image names from local and remote snapshots.
  /// Inputs: [local] and [remote] snapshots keyed by module.
  /// Returns: Ordered set of referenced image basenames.
  /// Side effects: None.
  /// Notes: Malformed payloads are ignored so image extraction never aborts.
  Set<String> _collectReferencedImages(
    Map<DataModule, String> local,
    Map<DataModule, String> remote,
  ) {
    final names = <String>{};
    for (final module in modules.modules) {
      final extractor = module.referencedImages;
      if (extractor == null) continue;
      for (final raw in [local[module], remote[module]]) {
        if (raw == null) continue;
        try {
          names.addAll(extractor(raw));
        } catch (_) {}
      }
    }
    return names;
  }

  /// Purpose: Synchronize referenced images additively in both directions with
  /// basic integrity checks and failure tracking for retry compensation.
  /// Inputs: [client], [appDir], held [lease], [references], and [token].
  /// Returns: Warnings plus failed upload/download basename lists.
  /// Side effects: Ensures remote `images/`, uploads/downloads missing files,
  /// and sets `_localDataChanged` when images are downloaded.
  /// Notes: Zero-byte local image files are treated as corrupt/missing so they
  /// are re-downloaded rather than masking missing cover art.
  Future<
    ({
      List<String> warnings,
      List<String> failedUploads,
      List<String> failedDownloads,
    })
  >
  _syncImages(
    WebDavClient client,
    Directory appDir,
    _ActiveLease lease,
    Set<String> references, {
    required SyncCancellationToken token,
  }) async {
    if (references.isEmpty) {
      return (
        warnings: const <String>[],
        failedUploads: const <String>[],
        failedDownloads: const <String>[],
      );
    }
    final imageDir = Directory(p.join(appDir.path, _imagesDirName));
    if (!await imageDir.exists()) await imageDir.create(recursive: true);
    await client.ensureRemoteSubDir(_imagesDirName);
    final localFiles = await _referencedLocalFiles(imageDir, references);
    final validLocalFiles = <File>[];
    for (final file in localFiles) {
      try {
        if (await file.length() > 0) {
          validLocalFiles.add(file);
        }
      } catch (_) {}
    }
    final localNames = validLocalFiles
        .map((file) => p.basename(file.path))
        .toSet();
    final remoteNames = await client.listSubDir(_imagesDirName);
    if (remoteNames == null) {
      return (
        warnings: const <String>[
          'Image sync skipped: could not list the remote images directory',
        ],
        failedUploads: const <String>[],
        failedDownloads: const <String>[],
      );
    }

    final warnings = <String>[];
    final failedUploads = <String>[];
    final failedDownloads = <String>[];
    final toUpload = validLocalFiles
        .where((file) => !remoteNames.contains(p.basename(file.path)))
        .toList();
    for (var index = 0; index < toUpload.length; index++) {
      token.throwIfCancelled();
      if (lease.lost) {
        warnings.add('Upload skipped after lock loss');
        failedUploads.addAll(
          toUpload.sublist(index).map((f) => p.basename(f.path)),
        );
        break;
      }
      final file = toUpload[index];
      final name = p.basename(file.path);
      _reportProgress(
        SyncPhase.uploadingImages,
        detail: name,
        current: index + 1,
        total: toUpload.length,
      );
      try {
        final bytes = await file.readAsBytes();
        await _uploadBytesWithSession(
          client,
          appDir,
          lease,
          '$_imagesDirName/$name',
          bytes,
          ifNoneMatchAll: conditionalImageUploads,
        );
      } on TimeoutException {
        warnings.add('Upload timed out: $name');
        failedUploads.add(name);
      } catch (error) {
        if (conditionalImageUploads && '$error'.contains('HTTP 412')) {
          // Concurrent upload of same image name -> verify content equality.
          try {
            final existingBytes = await client.downloadBytes(
              '$_imagesDirName/$name',
            );
            final localBytes = await file.readAsBytes();
            if (sha256BytesHex(existingBytes) != sha256BytesHex(localBytes)) {
              warnings.add('Image collision detected for $name; remote kept');
            }
          } catch (_) {
            warnings.add('Upload failed for $name: $error');
            failedUploads.add(name);
          }
        } else {
          warnings.add('Upload failed for $name: $error');
          failedUploads.add(name);
        }
      }
    }

    final toDownload = references
        .where(
          (name) => remoteNames.contains(name) && !localNames.contains(name),
        )
        .toList();
    for (var index = 0; index < toDownload.length; index++) {
      token.throwIfCancelled();
      final name = toDownload[index];
      _reportProgress(
        SyncPhase.downloadingImages,
        detail: name,
        current: index + 1,
        total: toDownload.length,
      );
      try {
        final bytes = await client.downloadBytes('$_imagesDirName/$name');
        if (!_isValidImageBytes(name, bytes)) {
          warnings.add('Download failed for $name: empty or corrupt image');
          failedDownloads.add(name);
          continue;
        }
        await atomicWriteBytes(File(p.join(imageDir.path, name)), bytes);
        _localDataChanged = true;
      } on TimeoutException {
        warnings.add('Download timed out: $name');
        failedDownloads.add(name);
      } catch (error) {
        warnings.add('Download failed for $name: $error');
        failedDownloads.add(name);
      }
    }
    return (
      warnings: warnings,
      failedUploads: failedUploads,
      failedDownloads: failedDownloads,
    );
  }

  /// Purpose: Upload referenced local images missing from the remote during
  /// force upload while distinguishing a missing directory (404) from a server
  /// listing failure (5xx/network).
  /// Inputs: [client], [appDir], held [lease], [references], [token].
  /// Returns: Non-fatal per-image warnings.
  /// Side effects: Ensures remote `images/` and uploads missing images.
  /// Notes: 404 on listing means remote `images/` has no files yet and uploads
  /// all referenced images; 5xx/network errors skip with a warning (P2-17).
  Future<List<String>> _forceUploadImages(
    WebDavClient client,
    Directory appDir,
    _ActiveLease lease,
    Set<String> references, {
    required SyncCancellationToken token,
  }) async {
    if (references.isEmpty) return const [];
    final imageDir = Directory(p.join(appDir.path, _imagesDirName));
    if (!await imageDir.exists()) return const [];
    await client.ensureRemoteSubDir(_imagesDirName);
    final localFiles = await _referencedLocalFiles(imageDir, references);
    final listing = await client.listSubDirDetailed(_imagesDirName);
    if (listing.status == RemoteListingStatus.error) {
      return const [
        'Image sync skipped: could not list the remote images directory',
      ];
    }
    final remoteNames = listing.entries ?? const <String>{};
    final toUpload = localFiles
        .where((file) => !remoteNames.contains(p.basename(file.path)))
        .toList();
    final warnings = <String>[];
    for (var index = 0; index < toUpload.length; index++) {
      token.throwIfCancelled();
      if (lease.lost) break;
      final file = toUpload[index];
      final name = p.basename(file.path);
      _reportProgress(
        SyncPhase.uploadingImages,
        detail: name,
        current: index + 1,
        total: toUpload.length,
      );
      try {
        await _uploadBytesWithSession(
          client,
          appDir,
          lease,
          '$_imagesDirName/$name',
          await file.readAsBytes(),
        );
      } on TimeoutException {
        warnings.add('Upload timed out: $name');
      } catch (error) {
        warnings.add('Upload failed for $name: $error');
      }
    }
    return warnings;
  }

  /// Purpose: Download referenced remote images missing locally during force
  /// download.
  /// Inputs: [client], [appDir], [references], [token].
  /// Returns: Non-fatal listing or per-image warnings.
  /// Side effects: Downloads missing remote images and sets
  /// `_localDataChanged`.
  /// Notes: Internal helper.
  Future<List<String>> _forceDownloadImages(
    WebDavClient client,
    Directory appDir,
    Set<String> references, {
    required SyncCancellationToken token,
  }) async {
    if (references.isEmpty) return const [];
    final imageDir = Directory(p.join(appDir.path, _imagesDirName));
    if (!await imageDir.exists()) await imageDir.create(recursive: true);
    final remoteNames = await client.listSubDir(_imagesDirName);
    if (remoteNames == null) {
      return const [
        'Image download skipped: could not list the remote images directory',
      ];
    }
    final localFiles = await _referencedLocalFiles(imageDir, references);
    final localNames = <String>{};
    for (final file in localFiles) {
      try {
        if (await file.length() > 0) {
          localNames.add(p.basename(file.path));
        }
      } catch (_) {}
    }
    final toDownload = references
        .where(
          (name) => remoteNames.contains(name) && !localNames.contains(name),
        )
        .toList();
    final warnings = <String>[];
    for (var index = 0; index < toDownload.length; index++) {
      token.throwIfCancelled();
      final name = toDownload[index];
      _reportProgress(
        SyncPhase.downloadingImages,
        detail: name,
        current: index + 1,
        total: toDownload.length,
      );
      try {
        final bytes = await client.downloadBytes('$_imagesDirName/$name');
        if (!_isValidImageBytes(name, bytes)) {
          warnings.add('Download failed for $name: empty or corrupt image');
          continue;
        }
        await atomicWriteBytes(File(p.join(imageDir.path, name)), bytes);
        _localDataChanged = true;
      } on TimeoutException {
        warnings.add('Download timed out: $name');
      } catch (error) {
        warnings.add('Download failed for $name: $error');
      }
    }
    return warnings;
  }

  /// Purpose: Validate downloaded image bytes for non-emptiness and optional
  /// magic-byte signatures.
  /// Inputs: [fileName] and [bytes].
  /// Returns: True when bytes pass integrity checks.
  /// Side effects: None.
  /// Notes: Rejects empty downloads unconditionally; magic-header validation
  /// activates when [validateImageHeaders] is true.
  bool _isValidImageBytes(String fileName, Uint8List bytes) {
    if (bytes.isEmpty) return false;
    if (!validateImageHeaders) return true;
    final ext = p.extension(fileName).toLowerCase();
    if (ext == '.png') {
      return bytes.length >= 8 &&
          bytes[0] == 0x89 &&
          bytes[1] == 0x50 &&
          bytes[2] == 0x4E &&
          bytes[3] == 0x47;
    }
    if (ext == '.jpg' || ext == '.jpeg') {
      return bytes.length >= 3 &&
          bytes[0] == 0xFF &&
          bytes[1] == 0xD8 &&
          bytes[2] == 0xFF;
    }
    if (ext == '.gif') {
      return bytes.length >= 6 &&
          bytes[0] == 0x47 &&
          bytes[1] == 0x49 &&
          bytes[2] == 0x46;
    }
    if (ext == '.webp') {
      return bytes.length >= 12 &&
          bytes[0] == 0x52 &&
          bytes[1] == 0x49 &&
          bytes[2] == 0x46 &&
          bytes[3] == 0x46 &&
          bytes[8] == 0x57 &&
          bytes[9] == 0x45 &&
          bytes[10] == 0x42 &&
          bytes[11] == 0x50;
    }
    return true;
  }

  /// Purpose: Enumerate direct local files referenced by module JSON.
  /// Inputs: [imageDir] and [references].
  /// Returns: Matching local image files.
  /// Side effects: Lists [imageDir].
  /// Notes: Internal helper.
  Future<List<File>> _referencedLocalFiles(
    Directory imageDir,
    Set<String> references,
  ) async {
    final files = <File>[];
    await for (final entity in imageDir.list()) {
      if (entity is File && references.contains(p.basename(entity.path))) {
        files.add(entity);
      }
    }
    return files;
  }

  /// Purpose: Resolve/create the local `.sync_base` directory.
  /// Inputs: [appDir].
  /// Returns: The `.sync_base` directory.
  /// Side effects: Creates `.sync_base` when missing.
  /// Notes: Internal helper.
  Future<Directory> _getBaseDir(Directory appDir) async {
    final directory = Directory(p.join(appDir.path, _syncBaseDirName));
    if (!await directory.exists()) await directory.create(recursive: true);
    return directory;
  }

  /// Purpose: Check whether a base snapshot file exists on disk.
  /// Inputs: [appDir], [fileName].
  /// Returns: True when `.sync_base/<fileName>` exists.
  /// Side effects: Checks filesystem metadata.
  /// Notes: Internal helper.
  Future<bool> _baseFileExists(Directory appDir, String fileName) async {
    final file = File(p.join(appDir.path, _syncBaseDirName, fileName));
    return file.exists();
  }

  /// Purpose: Read and validate one last-successful base snapshot with
  /// discriminated status so corrupt or unreadable bases never silently
  /// collapse into a no-base merge.
  /// Inputs: [appDir], [fileName], [module], optional [previouslySynced].
  /// Returns: [BaseSnapshotRead].
  /// Side effects: Reads `.sync_base/<fileName>`.
  /// Notes: Internal helper.
  Future<BaseSnapshotRead> _readBaseDetailed(
    Directory appDir,
    String fileName,
    DataModule module, {
    bool previouslySynced = false,
  }) async {
    final baseDir = await _getBaseDir(appDir);
    final file = File(p.join(baseDir.path, fileName));
    if (!await file.exists()) {
      return BaseSnapshotRead(
        status: previouslySynced
            ? BaseSnapshotStatus.missingUnexpectedly
            : BaseSnapshotStatus.neverInitialized,
      );
    }
    final String raw;
    try {
      raw = await file.readAsString();
    } catch (error) {
      return BaseSnapshotRead(
        status: BaseSnapshotStatus.readFailed,
        error: '$error',
      );
    }
    try {
      module.validate(raw);
    } catch (error) {
      return BaseSnapshotRead(
        status: BaseSnapshotStatus.corrupted,
        error: '$error',
      );
    }
    return BaseSnapshotRead(status: BaseSnapshotStatus.found, content: raw);
  }

  /// Purpose: Atomically save one last-successful base snapshot.
  /// Inputs: [appDir], [fileName], [content].
  /// Returns: A future completing after atomic replacement.
  /// Side effects: Writes `.sync_base/<fileName>`.
  /// Notes: Internal helper; called only after remote upload/download succeeds.
  Future<void> _saveBase(
    Directory appDir,
    String fileName,
    String content,
  ) async {
    final baseDir = await _getBaseDir(appDir);
    await atomicWriteString(File(p.join(baseDir.path, fileName)), content);
  }

  /// Purpose: Load or create the stable local WebDAV client ID.
  /// Inputs: [appDir].
  /// Returns: Non-empty client ID string.
  /// Side effects: Creates `.sync_base/client_id.txt` on first use.
  /// Notes: Internal helper.
  Future<String> _loadClientId(Directory appDir) async {
    final baseDir = await _getBaseDir(appDir);
    final file = File(p.join(baseDir.path, _clientIdFileName));
    if (await file.exists()) {
      final existing = (await file.readAsString()).trim();
      if (existing.isNotEmpty) return existing;
    }
    final id = _idGenerator();
    await atomicWriteString(file, id);
    return id;
  }

  /// Purpose: Read a local interrupted-upload marker.
  /// Inputs: [appDir].
  /// Returns: Parsed [WebDAVUploadLock], or null when absent/unreadable.
  /// Side effects: Reads `.sync_base/upload_lock.json`.
  /// Notes: Internal helper.
  Future<WebDAVUploadLock?> _readLocalUploadLock(Directory appDir) async {
    try {
      final baseDir = await _getBaseDir(appDir);
      final file = File(p.join(baseDir.path, _localLockFileName));
      if (!await file.exists()) return null;
      final json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      return WebDAVUploadLock.fromJson(json);
    } catch (_) {
      return null;
    }
  }

  /// Purpose: Persist the local interrupted-upload marker.
  /// Inputs: [appDir] and [lock].
  /// Returns: A future completing after atomic replacement.
  /// Side effects: Writes `.sync_base/upload_lock.json`.
  /// Notes: Internal helper.
  Future<void> _saveLocalUploadLock(
    Directory appDir,
    WebDAVUploadLock lock,
  ) async {
    final baseDir = await _getBaseDir(appDir);
    await atomicWriteString(
      File(p.join(baseDir.path, _localLockFileName)),
      jsonEncode(lock.toJson()),
    );
  }

  /// Purpose: Remove the local interrupted-upload marker when present.
  /// Inputs: [appDir].
  /// Returns: A future completing after removal (no-op if absent).
  /// Side effects: Deletes `.sync_base/upload_lock.json`.
  /// Notes: Internal helper.
  Future<void> _clearLocalUploadLock(Directory appDir) async {
    final baseDir = await _getBaseDir(appDir);
    final file = File(p.join(baseDir.path, _localLockFileName));
    if (await file.exists()) await file.delete();
  }

  /// Purpose: Inspect a leftover local upload marker (or deferred lock release)
  /// before acquisition.
  /// Inputs: [client], [appDir], [clientId], optional [priorJournal].
  /// Returns: Resumable token or blocking error with classification.
  /// Side effects: May clear stale local lock markers or release a pending
  /// lock from a previous run whose DELETE failed.
  /// Notes: Enforces `(clientId, token)` identity so another active session
  /// sharing the same `clientId` cannot be stolen.
  Future<
    ({
      String? resumeToken,
      String? error,
      SyncErrorCategory errorCategory,
      Duration? retryAfter,
    })
  >
  _prepareInterruptedUpload(
    WebDavClient client,
    Directory appDir,
    String clientId, {
    SyncJournalEntry? priorJournal,
  }) async {
    final localLock = await _readLocalUploadLock(appDir);
    final pendingRelease = priorJournal?.lockReleasePending ?? false;
    if (localLock == null && !pendingRelease) {
      return (
        resumeToken: null,
        error: null,
        errorCategory: SyncErrorCategory.none,
        retryAfter: null,
      );
    }

    final remote = await client.readRemoteUploadLockDetailed();
    if (remote.error != null) {
      return (
        resumeToken: null,
        error: remote.error,
        errorCategory: remote.errorCategory,
        retryAfter: remote.retryAfter,
      );
    }
    final remoteLock = remote.lock;
    if (remoteLock == null) {
      if (localLock != null) await _clearLocalUploadLock(appDir);
      return (
        resumeToken: null,
        error: null,
        errorCategory: SyncErrorCategory.none,
        retryAfter: null,
      );
    }

    // Reconcile a deferred release from a prior session if it still matches.
    if (pendingRelease &&
        priorJournal?.lockClientId != null &&
        priorJournal?.lockToken != null &&
        remoteLock.matches(
          priorJournal!.lockClientId!,
          priorJournal.lockToken!,
        )) {
      final del = await client.deleteWithResult(
        WebDavClient.lockFileName,
        etag: remote.etag,
      );
      if (del.deletedOrAbsent) {
        if (localLock != null) await _clearLocalUploadLock(appDir);
        return (
          resumeToken: null,
          error: null,
          errorCategory: SyncErrorCategory.none,
          retryAfter: null,
        );
      }
    }

    final now = _effectiveNowUtc(client, serverDate: remote.serverDate);
    if (localLock != null &&
        remoteLock.matches(localLock.clientId, localLock.token) &&
        localLock.clientId == clientId) {
      return (
        resumeToken: localLock.token,
        error: null,
        errorCategory: SyncErrorCategory.none,
        retryAfter: null,
      );
    }
    if (!remoteLock.isExpired(now)) {
      return (
        resumeToken: null,
        error: 'Another device is uploading; retry after the lock expires.',
        errorCategory: SyncErrorCategory.remoteLocked,
        retryAfter: null,
      );
    }
    if (localLock != null) await _clearLocalUploadLock(appDir);
    return (
      resumeToken: null,
      error: null,
      errorCategory: SyncErrorCategory.none,
      retryAfter: null,
    );
  }

  /// Purpose: Acquire or replace the remote upload lock using strict
  /// `(clientId, token)` ownership checks and server-clock expiry evaluation.
  /// Inputs: [client], [appDir], [clientId], optional [resumeToken].
  /// Returns: Active lease handle or contention/transport error.
  /// Side effects: Reads/writes remote `.lock` and local `upload_lock.json`.
  /// Notes: When the remote server returns no strong ETag on `.lock`, performs
  /// a post-write ownership verification GET so concurrent lock races cannot
  /// slip past unguarded PUTs (P2-02).
  Future<
    ({
      _ActiveLease? lease,
      String? error,
      SyncErrorCategory errorCategory,
      Duration? retryAfter,
    })
  >
  _acquireUploadSession(
    WebDavClient client,
    Directory appDir,
    String clientId, {
    String? resumeToken,
  }) async {
    final remote = await client.readRemoteUploadLockDetailed();
    if (remote.error != null) {
      return (
        lease: null,
        error: remote.error,
        errorCategory: remote.errorCategory,
        retryAfter: remote.retryAfter,
      );
    }
    if (remote.isCorrupt) {
      await journalStore.appendDiagnostic(
        appDir,
        SyncDiagnosticEvent(
          timestamp: _clock().toUtc(),
          event: 'CorruptRemoteLockObserved',
        ),
      );
      if (rejectCorruptRemoteLock) {
        return (
          lease: null,
          error: 'Remote upload lock file is corrupted; refusing to overwrite.',
          errorCategory: SyncErrorCategory.invalidData,
          retryAfter: null,
        );
      }
    }

    final now = _effectiveNowUtc(client, serverDate: remote.serverDate);
    final remoteLock = remote.lock;
    final canResumeRemote =
        remoteLock != null &&
        resumeToken != null &&
        remoteLock.matches(clientId, resumeToken);
    // P0-06: Only an expired lock or our own confirmed interrupted token may
    // be replaced — even another active session with the same clientId blocks!
    if (remoteLock != null && !canResumeRemote && !remoteLock.isExpired(now)) {
      return (
        lease: null,
        error: 'Another device is uploading; retry after the lock expires.',
        errorCategory: SyncErrorCategory.remoteLocked,
        retryAfter: null,
      );
    }

    final lock = WebDAVUploadLock(
      clientId: clientId,
      token: resumeToken ?? _idGenerator(),
      startedAt: now,
      updatedAt: now,
      ttlSeconds: client.lockTtlSeconds,
    );
    final write = await client.writeRemoteUploadLock(
      lock,
      ifMatchEtag: remote.etag,
      ifNoneMatchAll:
          remoteLock == null && !remote.isCorrupt && remote.etag == null,
    );
    if (write.error != null) {
      return (
        lease: null,
        error: write.is412
            ? 'Another device started uploading; retry after the lock expires.'
            : write.error,
        errorCategory: write.is412
            ? SyncErrorCategory.remoteLocked
            : SyncErrorCategory.unknown,
        retryAfter: null,
      );
    }

    // P2-02: When replacing an existing lock without strong ETag protection,
    // verify our token actually won on the server.
    if ((remoteLock != null || remote.isCorrupt) && remote.etag == null) {
      final verify = await client.readRemoteUploadLockDetailed();
      if (verify.error != null ||
          verify.lock == null ||
          !verify.lock!.matches(lock.clientId, lock.token)) {
        return (
          lease: null,
          error:
              'Another device started uploading; retry after the lock expires.',
          errorCategory: SyncErrorCategory.remoteLocked,
          retryAfter: null,
        );
      }
    }

    await _saveLocalUploadLock(appDir, lock);
    return (
      lease: _ActiveLease(
        session: UploadSession(clientId: clientId, token: lock.token),
        ttl: client.lockTtl,
      ),
      error: null,
      errorCategory: SyncErrorCategory.none,
      retryAfter: null,
    );
  }

  /// Purpose: Refresh ownership of a held upload session, verifying exact
  /// `(clientId, token)` ownership and resetting the monotonic lease timer.
  /// Inputs: [client], [appDir], [lease].
  /// Returns: Null on success, or an error string when lock ownership failed.
  /// Side effects: Updates remote `.lock`, local `upload_lock.json`, and
  /// [lease] state.
  /// Notes: Marks [lease] lost immediately if another session holds an active
  /// lock or if the conditional refresh fails with HTTP 412.
  Future<String?> _refreshUploadLock(
    WebDavClient client,
    Directory appDir,
    _ActiveLease lease,
  ) async {
    if (lease.lost) {
      return lease.lostReason ?? 'Upload lock was lost.';
    }
    final session = lease.session;
    final remote = await client.readRemoteUploadLockDetailed();
    if (remote.error != null) {
      return remote.error;
    }
    final now = _effectiveNowUtc(client, serverDate: remote.serverDate);
    final remoteLock = remote.lock;
    if (remoteLock != null &&
        !remoteLock.matches(session.clientId, session.token) &&
        !remoteLock.isExpired(now)) {
      const msg = 'Another device is uploading; retry after the lock expires.';
      lease.markLost(msg);
      return msg;
    }
    final lock =
        remoteLock != null &&
            remoteLock.matches(session.clientId, session.token)
        ? remoteLock.refreshed(now)
        : WebDAVUploadLock(
            clientId: session.clientId,
            token: session.token,
            startedAt: now,
            updatedAt: now,
            ttlSeconds: client.lockTtlSeconds,
          );
    final write = await client.writeRemoteUploadLock(
      lock,
      ifMatchEtag: remote.etag,
      ifNoneMatchAll:
          remoteLock == null && !remote.isCorrupt && remote.etag == null,
    );
    if (write.error != null) {
      final msg = write.is412
          ? 'Another device started uploading; retry after the lock expires.'
          : write.error!;
      if (write.is412) lease.markLost(msg);
      return msg;
    }
    lease.markRefreshed();
    await _saveLocalUploadLock(appDir, lock);
    return null;
  }

  /// Purpose: Upload string data after validating and heartbeat-refreshing the
  /// held lock, choosing the safe replacement strategy and reconciling
  /// uncertain writes before failing or retrying.
  /// Inputs: Transport/session/lease context, [name], [content], existence and
  /// expected ETag/hash metadata, cancellation [token], capability callbacks,
  /// and optional [onUncertainWrite] checkpoint hook.
  /// Returns: [UploadResult].
  /// Side effects: Refreshes lock, runs heartbeat (aborting transfer on lock
  /// loss), uploads payload, and reconciles ambiguous network outcomes via GET.
  /// Notes: Internal helper.
  Future<UploadResult> _uploadWithSession(
    WebDavClient client,
    Directory appDir,
    _ActiveLease lease,
    String name,
    String content, {
    required bool remoteExisted,
    required String? expectedRemoteEtag,
    required String? expectedRemoteHash,
    required SyncCancellationToken token,
    bool allowConditional = true,
    bool chunkingUnsupported = false,
    void Function()? onChunkingUnsupported,
    bool moveUnsupported = false,
    void Function()? onMoveUnsupported,
    Future<void> Function()? onUncertainWrite,
  }) async {
    token.throwIfCancelled();
    if (lease.lost || lease.isLeaseSuspect) {
      final check = await _refreshUploadLock(client, appDir, lease);
      if (check != null) {
        return UploadResult(
          error: check,
          errorCategory: SyncErrorCategory.remoteLocked,
        );
      }
    } else {
      final lockError = await _refreshUploadLock(client, appDir, lease);
      if (lockError != null) {
        return UploadResult(
          error: lockError,
          errorCategory: SyncErrorCategory.remoteLocked,
        );
      }
    }

    final useIfMatch =
        allowConditional && conditionalDataUploads && remoteExisted
        ? WebDavClient.strongEtag(expectedRemoteEtag)
        : null;
    final useIfNoneMatch =
        allowConditional && conditionalDataUploads && !remoteExisted;
    final targetHash = sha256Hex(content);

    final result = await client.withLockHeartbeat<UploadResult>(
      refreshLock: () async {
        final err = await _refreshUploadLock(client, appDir, lease);
        if (err != null) {
          throw StateError(err);
        }
      },
      onRefreshError: (error) {
        // P0-07: Lock refresh failure during transfer marks the lease lost and
        // cancels in-flight owned sockets immediately.
        final msg = '$error';
        lease.markLost(msg);
        token.cancel('Upload lock lost: $msg');
      },
      operation: () async {
        final useChunked =
            remoteExisted &&
            content.isNotEmpty &&
            !chunkingUnsupported &&
            (safeUploadStrategy == SafeUploadStrategy.chunkedV2 ||
                (safeUploadStrategy ==
                        SafeUploadStrategy.nextcloudChunkingAuto &&
                    isNextcloudFilesUrl(client.config.serverUrl)));
        if (useChunked) {
          final chunked = await client.uploadChunkedV2(
            name,
            utf8.encode(content),
            uploadId: 'myapps_${_idGenerator()}',
            ifMatchEtag: useIfMatch,
            ifNoneMatchAll: useIfNoneMatch,
          );
          if (!chunked.unsupported) return chunked;
          onChunkingUnsupported?.call();
        }

        if (remoteExisted &&
            content.isNotEmpty &&
            !moveUnsupported &&
            safeUploadStrategy == SafeUploadStrategy.stagedMove) {
          final staged = await client.uploadStagedWithMove(
            name,
            content,
            tempName: '.$name.tmp.${lease.session.token}',
            ifMatchEtag: useIfMatch,
            ifNoneMatchAll: useIfNoneMatch,
          );
          if (!staged.unsupported) return staged;
          onMoveUnsupported?.call();
        }

        return client.uploadDetailed(
          name,
          content,
          ifMatchEtag: useIfMatch,
          ifNoneMatchAll: useIfNoneMatch,
        );
      },
    );

    if (result.ok) {
      if (lease.lost) {
        return UploadResult(
          error: lease.lostReason ?? 'Upload lock was lost during transfer',
          uncertainWrite: true,
          errorCategory: SyncErrorCategory.remoteLocked,
        );
      }
      return result;
    }

    // P0-03: Reconcile uncertain writes before returning failure!
    if (result.uncertainWrite) {
      if (onUncertainWrite != null) {
        await onUncertainWrite();
      }
      final probe = await client.download(name);
      if (probe.status == RemoteFileStatus.found && probe.content != null) {
        final actualHash = sha256Hex(probe.content!);
        if (actualHash == targetHash) {
          await journalStore.appendDiagnostic(
            appDir,
            SyncDiagnosticEvent(
              timestamp: _clock().toUtc(),
              event: 'UncertainWriteConfirmedOnRemote',
              detail: name,
            ),
          );
          return UploadResult(
            statusCode: probe.statusCode,
            etag: probe.etag,
            serverDate: probe.serverDate,
          );
        }
        if (expectedRemoteHash != null && actualHash != expectedRemoteHash) {
          return const UploadResult(
            error:
                'Remote file changed concurrently while write outcome was uncertain',
            uncertainWrite: true,
            errorCategory: SyncErrorCategory.conflict,
          );
        }
      }
    }

    return result;
  }

  /// Purpose: Upload image bytes after lock validation and heartbeat refresh.
  /// Inputs: [client], [appDir], [lease], [name], [bytes], optional
  /// [ifNoneMatchAll].
  /// Returns: A future completing after the upload.
  /// Side effects: Refreshes lock, runs heartbeat, and uploads binary bytes.
  /// Notes: Internal helper; throws when lock ownership is lost.
  Future<void> _uploadBytesWithSession(
    WebDavClient client,
    Directory appDir,
    _ActiveLease lease,
    String name,
    Uint8List bytes, {
    bool ifNoneMatchAll = false,
  }) async {
    final lockError = await _refreshUploadLock(client, appDir, lease);
    if (lockError != null) throw Exception(lockError);
    await client.withLockHeartbeat(
      refreshLock: () async {
        final err = await _refreshUploadLock(client, appDir, lease);
        if (err != null) throw StateError(err);
      },
      onRefreshError: (error) {
        lease.markLost('$error');
      },
      operation: () =>
          client.uploadBytes(name, bytes, ifNoneMatchAll: ifNoneMatchAll),
    );
  }

  /// Purpose: Release a held upload session and clear its local marker only
  /// once remote deletion succeeds or the remote lock is already absent.
  /// Inputs: [client], [appDir], [lease], optional [activeJournal].
  /// Returns: A future completing after best-effort cleanup.
  /// Side effects: Deletes matching remote `.lock` and local
  /// `.sync_base/upload_lock.json`, or marks `lockReleasePending` in the
  /// journal if remote DELETE fails (P2-03).
  /// Notes: Internal helper; swallows release exceptions so sync results are
  /// preserved.
  Future<void> _releaseUploadSession(
    WebDavClient client, {
    required Directory? appDir,
    required _ActiveLease? lease,
    SyncJournalEntry? activeJournal,
  }) async {
    if (lease == null || appDir == null) return;
    final session = lease.session;
    try {
      final remote = await client.readRemoteUploadLockDetailed();
      if (remote.error != null) {
        // Cannot confirm remote lock state -> defer cleanup in journal.
        if (activeJournal != null) {
          await journalStore.writeJournal(
            appDir,
            activeJournal.copyWith(
              updatedAt: _clock().toUtc(),
              lockReleasePending: true,
            ),
          );
        }
        return;
      }
      if (remote.lock?.matches(session.clientId, session.token) ?? false) {
        final deleted = await client.deleteWithResult(
          WebDavClient.lockFileName,
          etag: remote.etag,
        );
        if (!deleted.deletedOrAbsent) {
          if (activeJournal != null) {
            await journalStore.writeJournal(
              appDir,
              activeJournal.copyWith(
                updatedAt: _clock().toUtc(),
                lockReleasePending: true,
              ),
            );
          }
          await journalStore.appendDiagnostic(
            appDir,
            SyncDiagnosticEvent(
              timestamp: _clock().toUtc(),
              event: 'LockReleaseDeferred',
              errorCategory: deleted.errorCategory,
            ),
          );
          return;
        }
      }
      await _clearLocalUploadLock(appDir);
    } catch (_) {}
  }

  /// Purpose: Persist a failure snapshot into `.sync_base/sync_state.json`.
  /// Inputs: [appDir], [previous], [endpointId], [error], [category], optional
  /// [retryAfter] and [syncedModules].
  /// Returns: A future completing after persistence.
  /// Side effects: Writes `.sync_base/sync_state.json`.
  /// Notes: Internal helper.
  Future<void> _recordFailedState(
    Directory appDir,
    PersistedSyncState previous, {
    required String endpointId,
    required String error,
    required SyncErrorCategory category,
    Duration? retryAfter,
    Set<String>? syncedModules,
  }) async {
    final nowUtc = _clock().toUtc();
    await journalStore.writeState(
      appDir,
      previous.copyWith(
        endpointId: endpointId,
        syncedModules: syncedModules,
        lastAttemptAt: nowUtc,
        lastFailureAt: nowUtc,
        lastError: error,
        lastErrorCategory: category,
        nextRetryAt: retryAfter == null ? null : nowUtc.add(retryAfter),
        healthState: _healthForError(category),
      ),
    );
  }

  /// Purpose: Map a [SyncErrorCategory] to the corresponding [SyncHealthState].
  /// Inputs: [category].
  /// Returns: Matching [SyncHealthState].
  /// Side effects: None.
  /// Notes: Internal helper.
  SyncHealthState _healthForError(SyncErrorCategory category) {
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
}
