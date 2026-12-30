/// Purpose: Persistent sync transaction journal, endpoint identity isolation,
/// persisted conflict/health status, and privacy-safe diagnostic logging.
/// Inputs: Active app directories, WebDAV configs, module hashes, and sync
/// lifecycle checkpoints.
/// Returns: Persisted journal entries, endpoint identities, sync health state,
/// and bounded diagnostic histories.
/// Side effects: Atomically writes device-local metadata under `.sync_base/`.
/// Notes: Every file created here lives inside `.sync_base/`, so it never
/// enters WebDAV uploads, local backups, or ZIP exports, and migrates
/// automatically with `migrateStorageContents` (invariant I2). Existing
/// `.sync_base/<module>.json` paths stay unchanged for the active endpoint.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../storage/atomic_io.dart';
import 'sync_coordinator.dart';
import 'webdav_config.dart';

/// Machine-readable classification for sync and transport failures.
enum SyncErrorCategory {
  /// No error.
  none,

  /// Offline, DNS failure, socket unreachable, or refused connection.
  networkUnavailable,

  /// Request or transaction timed out.
  timeout,

  /// Remote server returned HTTP 5xx (other than 507).
  serverError,

  /// Authentication failed (HTTP 401).
  authFailed,

  /// Authorization/permission refused (HTTP 403).
  permissionDenied,

  /// Remote conflict or missing parent collection (HTTP 409).
  conflict,

  /// HTTP 412 conditional precondition failed.
  preconditionFailed,

  /// Another client holds `.lock` or the server returned HTTP 423.
  remoteLocked,

  /// Server throttled the client (HTTP 429).
  rateLimited,

  /// Remote storage quota exceeded (HTTP 507).
  quotaExceeded,

  /// Resource missing (HTTP 404).
  notFound,

  /// Payload failed JSON/schema/module validation or integrity checks.
  invalidData,

  /// Guardrail blocked an abnormal mass deletion or unexpected wipe.
  dataAnomaly,

  /// Operation was cancelled (e.g. scheduler stop, config switch, restore).
  cancelled,

  /// A write request timed out or dropped before confirmation.
  uncertainWrite,

  /// Unclassified error.
  unknown,
}

/// High-level persisted sync health state surfaced to applications.
enum SyncHealthState {
  /// No sync has run yet.
  idle,

  /// Data and images synchronized cleanly.
  synced,

  /// Local edits have been saved and are awaiting upload.
  pendingChanges,

  /// A synchronization run is currently in flight.
  syncing,

  /// Waiting for network connectivity before retrying.
  waitingForNetwork,

  /// Waiting for another device's upload lock to release or expire.
  waitingForRemoteLock,

  /// True two-sided conflicts require manual user resolution.
  pendingConflicts,

  /// Data synced, but non-fatal warnings (e.g. image transfers) remain.
  partialSuccess,

  /// A previous sync was interrupted mid-flight and needs reconciliation.
  interrupted,

  /// Reconciling a remote write whose outcome was uncertain.
  reconcilingUncertainWrite,

  /// Sync paused after detecting an abnormal deletion or corrupted base.
  dataAnomaly,

  /// Sync is paused (e.g. privacy notice unacknowledged or disabled).
  paused,

  /// Most recent sync attempt failed.
  failed,
}

/// Persisted per-module checkpoint phase within one sync transaction.
enum SyncModulePhase {
  /// Module inputs were inspected and a write plan exists.
  planned,

  /// Merged output was staged locally prior to upload.
  localStaged,

  /// Upload to the remote server is in flight.
  uploading,

  /// Upload ended ambiguously; next run must inspect remote before retrying.
  uncertainWrite,

  /// Remote upload succeeded; local base snapshot commit is next.
  remoteCommitted,

  /// Local file, remote file, and base snapshot are all committed.
  committed,

  /// Module produced unresolved user conflicts.
  conflict,

  /// Module failed with a definite error.
  failed,
}

/// Purpose: Compute lowercase hexadecimal SHA-256 of UTF-8 [content].
/// Inputs: [content] string.
/// Returns: 64-character hex digest.
/// Side effects: None.
/// Notes: Used for journal reconciliation and snapshot comparison.
String sha256Hex(String content) =>
    sha256.convert(utf8.encode(content)).toString();

/// Purpose: Compute lowercase hexadecimal SHA-256 of raw [bytes].
/// Inputs: [bytes].
/// Returns: 64-character hex digest.
/// Side effects: None.
/// Notes: None.
String sha256BytesHex(List<int> bytes) => sha256.convert(bytes).toString();

/// Canonical, credential-free identity of one WebDAV sync target.
class SyncEndpointIdentity {
  /// Purpose: Create an endpoint identity value.
  /// Inputs: [normalizedServerUrl], [username], [normalizedRemotePath], and
  /// [fingerprint].
  /// Returns: A new [SyncEndpointIdentity].
  /// Side effects: None.
  /// Notes: Never stores passwords.
  const SyncEndpointIdentity({
    required this.normalizedServerUrl,
    required this.username,
    required this.normalizedRemotePath,
    required this.fingerprint,
  });

  /// Trimmed server URL without trailing slashes.
  final String normalizedServerUrl;

  /// Account username (trimmed).
  final String username;

  /// Leading-slash remote path without trailing slash (or `'/'`).
  final String normalizedRemotePath;

  /// Short SHA-256 hex digest identifying this target safely on disk.
  final String fingerprint;

  /// Purpose: Derive an endpoint identity from a [WebDAVConfig].
  /// Inputs: [config] and optional [defaultRemotePath] fallback.
  /// Returns: Canonical [SyncEndpointIdentity].
  /// Side effects: None.
  /// Notes: Passwords are never included in the fingerprint or serialized JSON.
  factory SyncEndpointIdentity.fromConfig(
    WebDAVConfig config, {
    String defaultRemotePath = '',
  }) {
    var server = config.serverUrl.trim();
    while (server.endsWith('/')) {
      server = server.substring(0, server.length - 1);
    }
    final user = config.username.trim();
    var remotePath = config.remotePath.trim();
    if (remotePath.isEmpty) remotePath = defaultRemotePath.trim();
    if (remotePath.isNotEmpty && !remotePath.startsWith('/')) {
      remotePath = '/$remotePath';
    }
    while (remotePath.length > 1 && remotePath.endsWith('/')) {
      remotePath = remotePath.substring(0, remotePath.length - 1);
    }
    final digest = sha256Hex('$server\n$user\n$remotePath').substring(0, 16);
    return SyncEndpointIdentity(
      normalizedServerUrl: server,
      username: user,
      normalizedRemotePath: remotePath,
      fingerprint: digest,
    );
  }

  /// Purpose: Decode a persisted endpoint identity from JSON.
  /// Inputs: [json] map.
  /// Returns: Parsed [SyncEndpointIdentity].
  /// Side effects: None.
  /// Notes: Throws on malformed input.
  factory SyncEndpointIdentity.fromJson(Map<String, dynamic> json) {
    return SyncEndpointIdentity(
      normalizedServerUrl: json['normalizedServerUrl'] as String? ?? '',
      username: json['username'] as String? ?? '',
      normalizedRemotePath: json['normalizedRemotePath'] as String? ?? '',
      fingerprint: json['fingerprint'] as String,
    );
  }

  /// Purpose: Encode this endpoint identity to JSON without secrets.
  /// Inputs: None.
  /// Returns: JSON-compatible map.
  /// Side effects: None.
  /// Notes: None.
  Map<String, dynamic> toJson() => {
    'normalizedServerUrl': normalizedServerUrl,
    'username': username,
    'normalizedRemotePath': normalizedRemotePath,
    'fingerprint': fingerprint,
  };

  @override
  bool operator ==(Object other) =>
      other is SyncEndpointIdentity && other.fingerprint == fingerprint;

  @override
  int get hashCode => fingerprint.hashCode;
}

/// Per-module checkpoint stored inside [SyncJournalEntry].
class SyncModuleCheckpoint {
  /// Purpose: Create a per-module transaction checkpoint.
  /// Inputs: [moduleId], [fileName], [phase], optional hashes/ETag/staging
  /// metadata, and optional [error].
  /// Returns: A new [SyncModuleCheckpoint].
  /// Side effects: None.
  /// Notes: None.
  const SyncModuleCheckpoint({
    required this.moduleId,
    required this.fileName,
    required this.phase,
    this.localHash,
    this.remoteHash,
    this.baseHash,
    this.targetHash,
    this.remoteEtag,
    this.stagedFileName,
    this.error,
  });

  /// Persisted module identifier.
  final String moduleId;

  /// Persisted module file name.
  final String fileName;

  /// Current checkpoint phase for this module.
  final SyncModulePhase phase;

  /// SHA-256 of the local file read at planning time (null if absent).
  final String? localHash;

  /// SHA-256 of the remote file downloaded at planning time (null if absent).
  final String? remoteHash;

  /// SHA-256 of the base snapshot read at planning time (null if absent).
  final String? baseHash;

  /// SHA-256 of the planned/merged target payload to upload/commit.
  final String? targetHash;

  /// Strong ETag observed when downloading the remote file.
  final String? remoteEtag;

  /// Optional staging file name inside `.sync_base/staging/`.
  final String? stagedFileName;

  /// Optional error recorded for this module.
  final String? error;

  /// Purpose: Return a copy with selected fields replaced.
  /// Inputs: Optional overrides.
  /// Returns: Updated [SyncModuleCheckpoint].
  /// Side effects: None.
  /// Notes: None.
  SyncModuleCheckpoint copyWith({
    SyncModulePhase? phase,
    String? localHash,
    String? remoteHash,
    String? baseHash,
    String? targetHash,
    String? remoteEtag,
    String? stagedFileName,
    String? error,
  }) => SyncModuleCheckpoint(
    moduleId: moduleId,
    fileName: fileName,
    phase: phase ?? this.phase,
    localHash: localHash ?? this.localHash,
    remoteHash: remoteHash ?? this.remoteHash,
    baseHash: baseHash ?? this.baseHash,
    targetHash: targetHash ?? this.targetHash,
    remoteEtag: remoteEtag ?? this.remoteEtag,
    stagedFileName: stagedFileName ?? this.stagedFileName,
    error: error ?? this.error,
  );

  /// Purpose: Decode a checkpoint from JSON.
  /// Inputs: [json] map.
  /// Returns: Parsed [SyncModuleCheckpoint].
  /// Side effects: None.
  /// Notes: Unknown phases fall back to [SyncModulePhase.planned].
  factory SyncModuleCheckpoint.fromJson(Map<String, dynamic> json) {
    return SyncModuleCheckpoint(
      moduleId: json['moduleId'] as String,
      fileName: json['fileName'] as String,
      phase: _enumByName(
        SyncModulePhase.values,
        json['phase'] as String?,
        SyncModulePhase.planned,
      ),
      localHash: json['localHash'] as String?,
      remoteHash: json['remoteHash'] as String?,
      baseHash: json['baseHash'] as String?,
      targetHash: json['targetHash'] as String?,
      remoteEtag: json['remoteEtag'] as String?,
      stagedFileName: json['stagedFileName'] as String?,
      error: json['error'] as String?,
    );
  }

  /// Purpose: Encode this checkpoint to JSON.
  /// Inputs: None.
  /// Returns: JSON-compatible map.
  /// Side effects: None.
  /// Notes: None.
  Map<String, dynamic> toJson() => {
    'moduleId': moduleId,
    'fileName': fileName,
    'phase': phase.name,
    if (localHash != null) 'localHash': localHash,
    if (remoteHash != null) 'remoteHash': remoteHash,
    if (baseHash != null) 'baseHash': baseHash,
    if (targetHash != null) 'targetHash': targetHash,
    if (remoteEtag != null) 'remoteEtag': remoteEtag,
    if (stagedFileName != null) 'stagedFileName': stagedFileName,
    if (error != null) 'error': error,
  };
}

/// Active persisted sync transaction written to `.sync_base/sync_journal.json`.
class SyncJournalEntry {
  /// Purpose: Create a persistent sync journal transaction entry.
  /// Inputs: Transaction identity, endpoint, epoch, timestamps, lock metadata,
  /// per-module checkpoints, and pending image sets.
  /// Returns: A new [SyncJournalEntry].
  /// Side effects: None.
  /// Notes: Timestamps are stored in UTC ISO-8601 format.
  const SyncJournalEntry({
    required this.transactionId,
    required this.operationKind,
    required this.endpointId,
    required this.configGeneration,
    required this.startedAt,
    required this.updatedAt,
    this.lockClientId,
    this.lockToken,
    this.lockReleasePending = false,
    this.modules = const {},
    this.pendingImageUploads = const [],
    this.pendingImageDownloads = const [],
  });

  /// Unique transaction identifier.
  final String transactionId;

  /// Operation kind recorded when this transaction began.
  final SyncOperationKind operationKind;

  /// Endpoint identity fingerprint for this transaction.
  final String endpointId;

  /// Coordinator configuration generation when this transaction started.
  final int configGeneration;

  /// Transaction start time (UTC).
  final DateTime startedAt;

  /// Last checkpoint update time (UTC).
  final DateTime updatedAt;

  /// Client ID owning the remote upload lock for this transaction.
  final String? lockClientId;

  /// Upload token owning the remote upload lock for this transaction.
  final String? lockToken;

  /// True when the remote `.lock` DELETE failed and still needs cleanup.
  final bool lockReleasePending;

  /// Per-module checkpoints keyed by `fileName`.
  final Map<String, SyncModuleCheckpoint> modules;

  /// Referenced image basenames whose upload has not completed yet.
  final List<String> pendingImageUploads;

  /// Referenced image basenames whose download has not completed yet.
  final List<String> pendingImageDownloads;

  /// Purpose: Return whether any module has an unverified uncertain write.
  /// Inputs: None.
  /// Returns: True when at least one module is in [SyncModulePhase.uncertainWrite].
  /// Side effects: None.
  /// Notes: None.
  bool get hasUncertainWrites => modules.values.any(
    (checkpoint) => checkpoint.phase == SyncModulePhase.uncertainWrite,
  );

  /// Purpose: Return a copy with selected fields replaced.
  /// Inputs: Optional field overrides.
  /// Returns: Updated [SyncJournalEntry].
  /// Side effects: None.
  /// Notes: None.
  SyncJournalEntry copyWith({
    DateTime? updatedAt,
    String? lockClientId,
    String? lockToken,
    bool? lockReleasePending,
    Map<String, SyncModuleCheckpoint>? modules,
    List<String>? pendingImageUploads,
    List<String>? pendingImageDownloads,
  }) => SyncJournalEntry(
    transactionId: transactionId,
    operationKind: operationKind,
    endpointId: endpointId,
    configGeneration: configGeneration,
    startedAt: startedAt,
    updatedAt: updatedAt ?? this.updatedAt,
    lockClientId: lockClientId ?? this.lockClientId,
    lockToken: lockToken ?? this.lockToken,
    lockReleasePending: lockReleasePending ?? this.lockReleasePending,
    modules: modules ?? this.modules,
    pendingImageUploads: pendingImageUploads ?? this.pendingImageUploads,
    pendingImageDownloads: pendingImageDownloads ?? this.pendingImageDownloads,
  );

  /// Purpose: Decode a persisted journal entry from JSON.
  /// Inputs: [json] map.
  /// Returns: Parsed [SyncJournalEntry].
  /// Side effects: None.
  /// Notes: None.
  factory SyncJournalEntry.fromJson(Map<String, dynamic> json) {
    final rawModules = json['modules'] as Map<String, dynamic>? ?? const {};
    final parsedModules = <String, SyncModuleCheckpoint>{};
    for (final entry in rawModules.entries) {
      if (entry.value is Map<String, dynamic>) {
        parsedModules[entry.key] = SyncModuleCheckpoint.fromJson(
          entry.value as Map<String, dynamic>,
        );
      }
    }
    return SyncJournalEntry(
      transactionId: json['transactionId'] as String,
      operationKind: _enumByName(
        SyncOperationKind.values,
        json['operationKind'] as String?,
        SyncOperationKind.sync,
      ),
      endpointId: json['endpointId'] as String? ?? '',
      configGeneration: json['configGeneration'] as int? ?? 0,
      startedAt: DateTime.parse(json['startedAt'] as String).toUtc(),
      updatedAt: DateTime.parse(json['updatedAt'] as String).toUtc(),
      lockClientId: json['lockClientId'] as String?,
      lockToken: json['lockToken'] as String?,
      lockReleasePending: json['lockReleasePending'] as bool? ?? false,
      modules: parsedModules,
      pendingImageUploads: (json['pendingImageUploads'] as List<dynamic>? ?? [])
          .whereType<String>()
          .toList(),
      pendingImageDownloads:
          (json['pendingImageDownloads'] as List<dynamic>? ?? [])
              .whereType<String>()
              .toList(),
    );
  }

  /// Purpose: Encode this journal entry to JSON.
  /// Inputs: None.
  /// Returns: JSON-compatible map.
  /// Side effects: None.
  /// Notes: None.
  Map<String, dynamic> toJson() => {
    'version': 1,
    'transactionId': transactionId,
    'operationKind': operationKind.name,
    'endpointId': endpointId,
    'configGeneration': configGeneration,
    'startedAt': startedAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    if (lockClientId != null) 'lockClientId': lockClientId,
    if (lockToken != null) 'lockToken': lockToken,
    'lockReleasePending': lockReleasePending,
    'modules': {
      for (final entry in modules.entries) entry.key: entry.value.toJson(),
    },
    if (pendingImageUploads.isNotEmpty)
      'pendingImageUploads': pendingImageUploads,
    if (pendingImageDownloads.isNotEmpty)
      'pendingImageDownloads': pendingImageDownloads,
  };
}

/// Persisted summary of unresolved conflicts for one module so conflict status
/// survives app restarts.
class PersistedPendingConflict {
  /// Purpose: Create a persisted pending conflict summary.
  /// Inputs: [moduleId], [fileName], [conflictIds], snapshot hashes, and
  /// [detectedAt].
  /// Returns: A new [PersistedPendingConflict].
  /// Side effects: None.
  /// Notes: Stores IDs and digests only — no private record content.
  const PersistedPendingConflict({
    required this.moduleId,
    required this.fileName,
    required this.conflictIds,
    required this.localHash,
    required this.remoteHash,
    this.baseHash,
    required this.detectedAt,
  });

  /// Module identifier.
  final String moduleId;

  /// Module file name.
  final String fileName;

  /// Ordered conflict resolution keys that remained unresolved.
  final List<String> conflictIds;

  /// SHA-256 of the local file when the conflict was detected.
  final String localHash;

  /// SHA-256 of the remote file when the conflict was detected.
  final String remoteHash;

  /// SHA-256 of the base snapshot when the conflict was detected.
  final String? baseHash;

  /// UTC timestamp when this conflict was recorded.
  final DateTime detectedAt;

  /// Purpose: Decode a persisted pending conflict from JSON.
  /// Inputs: [json] map.
  /// Returns: Parsed [PersistedPendingConflict].
  /// Side effects: None.
  /// Notes: None.
  factory PersistedPendingConflict.fromJson(Map<String, dynamic> json) {
    return PersistedPendingConflict(
      moduleId: json['moduleId'] as String,
      fileName: json['fileName'] as String,
      conflictIds: (json['conflictIds'] as List<dynamic>? ?? const [])
          .whereType<String>()
          .toList(),
      localHash: json['localHash'] as String? ?? '',
      remoteHash: json['remoteHash'] as String? ?? '',
      baseHash: json['baseHash'] as String?,
      detectedAt: DateTime.parse(json['detectedAt'] as String).toUtc(),
    );
  }

  /// Purpose: Encode this conflict summary to JSON.
  /// Inputs: None.
  /// Returns: JSON-compatible map.
  /// Side effects: None.
  /// Notes: None.
  Map<String, dynamic> toJson() => {
    'moduleId': moduleId,
    'fileName': fileName,
    'conflictIds': conflictIds,
    'localHash': localHash,
    'remoteHash': remoteHash,
    if (baseHash != null) 'baseHash': baseHash,
    'detectedAt': detectedAt.toUtc().toIso8601String(),
  };
}

/// Durable device-local sync status and dirty-generation state.
class PersistedSyncState {
  /// Purpose: Create a persisted sync state snapshot.
  /// Inputs: Generation counters, endpoint fingerprint, synced module list,
  /// timestamps, failure metadata, pending image queues, and [healthState].
  /// Returns: A new [PersistedSyncState].
  /// Side effects: None.
  /// Notes: All timestamps are normalized to UTC on serialization.
  const PersistedSyncState({
    this.dirtyGeneration = 0,
    this.completedGeneration = 0,
    this.endpointId,
    this.syncedModules = const {},
    this.lastAttemptAt,
    this.lastConnectedAt,
    this.lastDataSyncAt,
    this.lastImageSyncAt,
    this.lastFailureAt,
    this.lastError,
    this.lastErrorCategory = SyncErrorCategory.none,
    this.nextRetryAt,
    this.hasPendingConflicts = false,
    this.hasUncertainWrites = false,
    this.pendingImageUploads = const [],
    this.pendingImageDownloads = const [],
    this.healthState = SyncHealthState.idle,
  });

  /// Highest local dirty generation recorded on this device.
  final int dirtyGeneration;

  /// Highest dirty generation confirmed fully synchronized.
  final int completedGeneration;

  /// Active endpoint identity fingerprint.
  final String? endpointId;

  /// Module file names that have completed at least one sync on this endpoint.
  final Set<String> syncedModules;

  /// UTC timestamp of the last sync attempt.
  final DateTime? lastAttemptAt;

  /// UTC timestamp of the last successful server contact.
  final DateTime? lastConnectedAt;

  /// UTC timestamp of the last complete data-module sync.
  final DateTime? lastDataSyncAt;

  /// UTC timestamp of the last warning-free image sync.
  final DateTime? lastImageSyncAt;

  /// UTC timestamp of the last failure.
  final DateTime? lastFailureAt;

  /// Most recent error message, if any.
  final String? lastError;

  /// Category of the most recent failure.
  final SyncErrorCategory lastErrorCategory;

  /// Scheduled UTC timestamp for the next automatic retry, if any.
  final DateTime? nextRetryAt;

  /// Whether unresolved manual conflicts remain pending.
  final bool hasPendingConflicts;

  /// Whether an unverified remote write still requires reconciliation.
  final bool hasUncertainWrites;

  /// Image basenames still awaiting upload compensation.
  final List<String> pendingImageUploads;

  /// Image basenames still awaiting download compensation.
  final List<String> pendingImageDownloads;

  /// Overall sync health classification.
  final SyncHealthState healthState;

  /// Purpose: Report whether local modifications remain unsynced.
  /// Inputs: None.
  /// Returns: True when `dirtyGeneration > completedGeneration`.
  /// Side effects: None.
  /// Notes: None.
  bool get hasPendingLocalChanges => dirtyGeneration > completedGeneration;

  /// Purpose: Return a copy with selected fields replaced.
  /// Inputs: Optional overrides; use sentinel clear flags where nulling fields.
  /// Returns: Updated [PersistedSyncState].
  /// Side effects: None.
  /// Notes: None.
  PersistedSyncState copyWith({
    int? dirtyGeneration,
    int? completedGeneration,
    String? endpointId,
    Set<String>? syncedModules,
    DateTime? lastAttemptAt,
    DateTime? lastConnectedAt,
    DateTime? lastDataSyncAt,
    DateTime? lastImageSyncAt,
    DateTime? lastFailureAt,
    String? lastError,
    bool clearLastError = false,
    SyncErrorCategory? lastErrorCategory,
    DateTime? nextRetryAt,
    bool clearNextRetryAt = false,
    bool? hasPendingConflicts,
    bool? hasUncertainWrites,
    List<String>? pendingImageUploads,
    List<String>? pendingImageDownloads,
    SyncHealthState? healthState,
  }) => PersistedSyncState(
    dirtyGeneration: dirtyGeneration ?? this.dirtyGeneration,
    completedGeneration: completedGeneration ?? this.completedGeneration,
    endpointId: endpointId ?? this.endpointId,
    syncedModules: syncedModules ?? this.syncedModules,
    lastAttemptAt: lastAttemptAt ?? this.lastAttemptAt,
    lastConnectedAt: lastConnectedAt ?? this.lastConnectedAt,
    lastDataSyncAt: lastDataSyncAt ?? this.lastDataSyncAt,
    lastImageSyncAt: lastImageSyncAt ?? this.lastImageSyncAt,
    lastFailureAt: lastFailureAt ?? this.lastFailureAt,
    lastError: clearLastError ? null : (lastError ?? this.lastError),
    lastErrorCategory: lastErrorCategory ?? this.lastErrorCategory,
    nextRetryAt: clearNextRetryAt ? null : (nextRetryAt ?? this.nextRetryAt),
    hasPendingConflicts: hasPendingConflicts ?? this.hasPendingConflicts,
    hasUncertainWrites: hasUncertainWrites ?? this.hasUncertainWrites,
    pendingImageUploads: pendingImageUploads ?? this.pendingImageUploads,
    pendingImageDownloads: pendingImageDownloads ?? this.pendingImageDownloads,
    healthState: healthState ?? this.healthState,
  );

  /// Purpose: Decode a persisted sync state from JSON.
  /// Inputs: [json] map.
  /// Returns: Parsed [PersistedSyncState].
  /// Side effects: None.
  /// Notes: Tolerates missing keys from older versions.
  factory PersistedSyncState.fromJson(Map<String, dynamic> json) {
    DateTime? parseTs(String key) {
      final raw = json[key];
      return raw is String ? DateTime.tryParse(raw)?.toUtc() : null;
    }

    return PersistedSyncState(
      dirtyGeneration: json['dirtyGeneration'] as int? ?? 0,
      completedGeneration: json['completedGeneration'] as int? ?? 0,
      endpointId: json['endpointId'] as String?,
      syncedModules: (json['syncedModules'] as List<dynamic>? ?? const [])
          .whereType<String>()
          .toSet(),
      lastAttemptAt: parseTs('lastAttemptAt'),
      lastConnectedAt: parseTs('lastConnectedAt'),
      lastDataSyncAt: parseTs('lastDataSyncAt'),
      lastImageSyncAt: parseTs('lastImageSyncAt'),
      lastFailureAt: parseTs('lastFailureAt'),
      lastError: json['lastError'] as String?,
      lastErrorCategory: _enumByName(
        SyncErrorCategory.values,
        json['lastErrorCategory'] as String?,
        SyncErrorCategory.none,
      ),
      nextRetryAt: parseTs('nextRetryAt'),
      hasPendingConflicts: json['hasPendingConflicts'] as bool? ?? false,
      hasUncertainWrites: json['hasUncertainWrites'] as bool? ?? false,
      pendingImageUploads:
          (json['pendingImageUploads'] as List<dynamic>? ?? const [])
              .whereType<String>()
              .toList(),
      pendingImageDownloads:
          (json['pendingImageDownloads'] as List<dynamic>? ?? const [])
              .whereType<String>()
              .toList(),
      healthState: _enumByName(
        SyncHealthState.values,
        json['healthState'] as String?,
        SyncHealthState.idle,
      ),
    );
  }

  /// Purpose: Encode this sync state to JSON.
  /// Inputs: None.
  /// Returns: JSON-compatible map.
  /// Side effects: None.
  /// Notes: None.
  Map<String, dynamic> toJson() => {
    'version': 1,
    'dirtyGeneration': dirtyGeneration,
    'completedGeneration': completedGeneration,
    if (endpointId != null) 'endpointId': endpointId,
    'syncedModules': syncedModules.toList()..sort(),
    if (lastAttemptAt != null)
      'lastAttemptAt': lastAttemptAt!.toUtc().toIso8601String(),
    if (lastConnectedAt != null)
      'lastConnectedAt': lastConnectedAt!.toUtc().toIso8601String(),
    if (lastDataSyncAt != null)
      'lastDataSyncAt': lastDataSyncAt!.toUtc().toIso8601String(),
    if (lastImageSyncAt != null)
      'lastImageSyncAt': lastImageSyncAt!.toUtc().toIso8601String(),
    if (lastFailureAt != null)
      'lastFailureAt': lastFailureAt!.toUtc().toIso8601String(),
    if (lastError != null) 'lastError': lastError,
    'lastErrorCategory': lastErrorCategory.name,
    if (nextRetryAt != null)
      'nextRetryAt': nextRetryAt!.toUtc().toIso8601String(),
    'hasPendingConflicts': hasPendingConflicts,
    'hasUncertainWrites': hasUncertainWrites,
    if (pendingImageUploads.isNotEmpty)
      'pendingImageUploads': pendingImageUploads,
    if (pendingImageDownloads.isNotEmpty)
      'pendingImageDownloads': pendingImageDownloads,
    'healthState': healthState.name,
  };
}

/// One privacy-safe structured diagnostic event recorded under `.sync_base/`.
class SyncDiagnosticEvent {
  /// Purpose: Create a structured diagnostic event.
  /// Inputs: [timestamp], [event] name, and optional non-sensitive metadata.
  /// Returns: A new [SyncDiagnosticEvent].
  /// Side effects: None.
  /// Notes: Never store credentials, URLs, API keys, or user payload text.
  const SyncDiagnosticEvent({
    required this.timestamp,
    required this.event,
    this.generation,
    this.moduleId,
    this.phase,
    this.errorCategory,
    this.detail,
  });

  /// Event timestamp in UTC.
  final DateTime timestamp;

  /// Machine-readable event name (e.g. `SyncStarted`, `RemoteWriteUncertain`).
  final String event;

  /// Optional dirty/config generation number.
  final int? generation;

  /// Optional module identifier.
  final String? moduleId;

  /// Optional module or sync phase name.
  final String? phase;

  /// Optional classified error category.
  final SyncErrorCategory? errorCategory;

  /// Short scrubbed detail string (counts, short hash prefix, HTTP code).
  final String? detail;

  /// Purpose: Decode a diagnostic event from JSON.
  /// Inputs: [json] map.
  /// Returns: Parsed [SyncDiagnosticEvent].
  /// Side effects: None.
  /// Notes: None.
  factory SyncDiagnosticEvent.fromJson(Map<String, dynamic> json) {
    final rawCategory = json['errorCategory'] as String?;
    return SyncDiagnosticEvent(
      timestamp: DateTime.parse(json['ts'] as String).toUtc(),
      event: json['event'] as String,
      generation: json['generation'] as int?,
      moduleId: json['moduleId'] as String?,
      phase: json['phase'] as String?,
      errorCategory: rawCategory == null
          ? null
          : _enumByName(
              SyncErrorCategory.values,
              rawCategory,
              SyncErrorCategory.unknown,
            ),
      detail: json['detail'] as String?,
    );
  }

  /// Purpose: Encode this diagnostic event to compact JSON.
  /// Inputs: None.
  /// Returns: JSON-compatible map.
  /// Side effects: None.
  /// Notes: None.
  Map<String, dynamic> toJson() => {
    'ts': timestamp.toUtc().toIso8601String(),
    'event': event,
    if (generation != null) 'generation': generation,
    if (moduleId != null) 'moduleId': moduleId,
    if (phase != null) 'phase': phase,
    if (errorCategory != null) 'errorCategory': errorCategory!.name,
    if (detail != null) 'detail': detail,
  };
}

/// Persists sync journal transactions, endpoint namespace swaps, pending
/// conflict summaries, health state, staging payloads, and diagnostic logs
/// under `.sync_base/`.
class SyncJournalStore {
  /// Purpose: Create a store with an optional diagnostic entry cap.
  /// Inputs: [maxDiagnosticEntries] (default 200).
  /// Returns: A new [SyncJournalStore].
  /// Side effects: None.
  /// Notes: Stateless helper; operates against whatever [appDir] is supplied.
  const SyncJournalStore({this.maxDiagnosticEntries = 200});

  static const _syncBaseDirName = '.sync_base';
  static const _journalFileName = 'sync_journal.json';
  static const _stateFileName = 'sync_state.json';
  static const _pendingConflictsFileName = 'pending_conflicts.json';
  static const _endpointIdentityFileName = 'endpoint_identity.json';
  static const _diagnosticsFileName = 'sync_diag.jsonl';
  static const _endpointsDirName = 'endpoints';
  static const _stagingDirName = 'staging';
  static const _prettyJson = JsonEncoder.withIndent('  ');
  // The engine and scheduler have independent store instances in the same isolate.
  static final _stateWrites = AtomicWriteQueue();

  /// Maximum number of lines retained in `.sync_base/sync_diag.jsonl`.
  final int maxDiagnosticEntries;

  /// Purpose: Resolve and ensure `.sync_base` under [appDir].
  /// Inputs: [appDir].
  /// Returns: The `.sync_base` directory.
  /// Side effects: Creates `.sync_base` if absent.
  /// Notes: None.
  Future<Directory> _baseDir(Directory appDir) async {
    final dir = Directory(p.join(appDir.path, _syncBaseDirName));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// Purpose: Read the active sync transaction journal if present.
  /// Inputs: [appDir].
  /// Returns: Parsed [SyncJournalEntry], or null when absent/unparseable.
  /// Side effects: Reads `.sync_base/sync_journal.json`.
  /// Notes: None.
  Future<SyncJournalEntry?> readJournal(Directory appDir) async {
    try {
      final file = File(
        p.join(appDir.path, _syncBaseDirName, _journalFileName),
      );
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return null;
      return SyncJournalEntry.fromJson(decoded);
    } catch (_) {
      return null;
    }
  }

  /// Purpose: Atomically persist the active sync transaction journal.
  /// Inputs: [appDir], [entry].
  /// Returns: A future completing after the write.
  /// Side effects: Atomically replaces `.sync_base/sync_journal.json`.
  /// Notes: None.
  Future<void> writeJournal(Directory appDir, SyncJournalEntry entry) async {
    final dir = await _baseDir(appDir);
    await atomicWriteString(
      File(p.join(dir.path, _journalFileName)),
      _prettyJson.convert(entry.toJson()),
    );
  }

  /// Purpose: Remove the active sync journal and any staging payloads after a
  /// clean completion or endpoint switch.
  /// Inputs: [appDir].
  /// Returns: A future completing after cleanup.
  /// Side effects: Deletes `.sync_base/sync_journal.json` and staged files.
  /// Notes: Best-effort cleanup of staging directory.
  Future<void> clearJournal(Directory appDir) async {
    final file = File(p.join(appDir.path, _syncBaseDirName, _journalFileName));
    if (await file.exists()) {
      await file.delete();
    }
    await clearStaging(appDir);
  }

  /// Purpose: Atomically write a staged payload for [fileName] before local or
  /// remote commit.
  /// Inputs: [appDir], [fileName], [content].
  /// Returns: Staged file basename under `.sync_base/staging/`.
  /// Side effects: Writes `.sync_base/staging/<fileName>.staged`.
  /// Notes: Allows crash recovery without modifying the base snapshot early.
  Future<String> writeStagedPayload(
    Directory appDir,
    String fileName,
    String content,
  ) async {
    final stagedName = '${p.basename(fileName)}.staged';
    final stagingDir = Directory(
      p.join(appDir.path, _syncBaseDirName, _stagingDirName),
    );
    if (!await stagingDir.exists()) {
      await stagingDir.create(recursive: true);
    }
    await atomicWriteString(File(p.join(stagingDir.path, stagedName)), content);
    return stagedName;
  }

  /// Purpose: Read a previously staged payload if present.
  /// Inputs: [appDir], [stagedName].
  /// Returns: Staged string content or null when absent/unreadable.
  /// Side effects: Reads from `.sync_base/staging/`.
  /// Notes: None.
  Future<String?> readStagedPayload(Directory appDir, String stagedName) async {
    try {
      final file = File(
        p.join(
          appDir.path,
          _syncBaseDirName,
          _stagingDirName,
          p.basename(stagedName),
        ),
      );
      if (!await file.exists()) return null;
      return await file.readAsString();
    } catch (_) {
      return null;
    }
  }

  /// Purpose: Remove all staged payloads under `.sync_base/staging/`.
  /// Inputs: [appDir].
  /// Returns: A future completing after cleanup.
  /// Side effects: Deletes `.sync_base/staging/` if present.
  /// Notes: Best-effort; errors are swallowed.
  Future<void> clearStaging(Directory appDir) async {
    try {
      final stagingDir = Directory(
        p.join(appDir.path, _syncBaseDirName, _stagingDirName),
      );
      if (await stagingDir.exists()) {
        await stagingDir.delete(recursive: true);
      }
    } catch (_) {}
  }

  /// Purpose: Read persisted pending conflict summaries.
  /// Inputs: [appDir].
  /// Returns: List of [PersistedPendingConflict] (empty when absent).
  /// Side effects: Reads `.sync_base/pending_conflicts.json`.
  /// Notes: None.
  Future<List<PersistedPendingConflict>> readPendingConflicts(
    Directory appDir,
  ) async {
    try {
      final file = File(
        p.join(appDir.path, _syncBaseDirName, _pendingConflictsFileName),
      );
      if (!await file.exists()) return const [];
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return const [];
      final list = decoded['conflicts'];
      if (list is! List<dynamic>) return const [];
      return list
          .whereType<Map<String, dynamic>>()
          .map(PersistedPendingConflict.fromJson)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// Purpose: Persist or clear unresolved conflict summaries.
  /// Inputs: [appDir], [conflicts].
  /// Returns: A future completing after persistence.
  /// Side effects: Writes or deletes `.sync_base/pending_conflicts.json`.
  /// Notes: Writing an empty list removes the file.
  Future<void> writePendingConflicts(
    Directory appDir,
    List<PersistedPendingConflict> conflicts,
  ) async {
    final file = File(
      p.join(appDir.path, _syncBaseDirName, _pendingConflictsFileName),
    );
    if (conflicts.isEmpty) {
      if (await file.exists()) await file.delete();
      return;
    }
    await _baseDir(appDir);
    await atomicWriteString(
      file,
      _prettyJson.convert({
        'version': 1,
        'conflicts': conflicts.map((c) => c.toJson()).toList(),
      }),
    );
  }

  /// Purpose: Read persisted device-local sync state.
  /// Inputs: [appDir].
  /// Returns: Parsed [PersistedSyncState], or an empty default when absent.
  /// Side effects: Reads `.sync_base/sync_state.json`.
  /// Notes: None.
  Future<PersistedSyncState> readState(Directory appDir) async {
    try {
      final file = File(p.join(appDir.path, _syncBaseDirName, _stateFileName));
      if (!await file.exists()) return const PersistedSyncState();
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return const PersistedSyncState();
      return PersistedSyncState.fromJson(decoded);
    } catch (_) {
      return const PersistedSyncState();
    }
  }

  /// Purpose: Atomically persist device-local sync state.
  /// Inputs: [appDir], [state].
  /// Returns: A future completing after write.
  /// Side effects: Atomically replaces `.sync_base/sync_state.json`.
  /// Notes: A long sync must not rewind generations saved while it was running.
  Future<void> writeState(Directory appDir, PersistedSyncState state) =>
      updateState(
        appDir,
        (latest) => state.copyWith(
          dirtyGeneration: latest.dirtyGeneration > state.dirtyGeneration
              ? latest.dirtyGeneration
              : state.dirtyGeneration,
          completedGeneration:
              latest.completedGeneration > state.completedGeneration
              ? latest.completedGeneration
              : state.completedGeneration,
        ),
      );

  /// Purpose: Serialize scheduler and engine read-modify-write operations.
  /// Inputs: Storage root and a pure update of the latest persisted state.
  /// Returns: Completion after the atomic replacement, if needed.
  /// Side effects: Writes only when the serialized state changes.
  /// Notes: The queue covers the read as well as the replacement.
  Future<void> updateState(
    Directory appDir,
    PersistedSyncState Function(PersistedSyncState) update,
  ) => _stateWrites.enqueue(() async {
    final current = await readState(appDir);
    final content = _prettyJson.convert(update(current).toJson());
    final file = File(p.join(appDir.path, _syncBaseDirName, _stateFileName));
    if (content == _prettyJson.convert(current.toJson()) &&
        await file.exists()) {
      return;
    }
    await atomicWriteString(file, content);
  });

  /// Purpose: Read the active WebDAV endpoint identity if recorded.
  /// Inputs: [appDir].
  /// Returns: Recorded [SyncEndpointIdentity], or null when not yet initialized.
  /// Side effects: Reads `.sync_base/endpoint_identity.json`.
  /// Notes: None.
  Future<SyncEndpointIdentity?> readEndpointIdentity(Directory appDir) async {
    try {
      final file = File(
        p.join(appDir.path, _syncBaseDirName, _endpointIdentityFileName),
      );
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return null;
      return SyncEndpointIdentity.fromJson(decoded);
    } catch (_) {
      return null;
    }
  }

  /// Purpose: Ensure `.sync_base/<module>.json` snapshots belong to [target],
  /// archiving and swapping namespaces when the user switched servers/accounts.
  /// Inputs: [appDir], [target] endpoint identity, and [moduleFileNames].
  /// Returns: `({bool switched, SyncEndpointIdentity? previous})`.
  /// Side effects: May move active module base snapshots into
  /// `.sync_base/endpoints/<old>/`, restore `.sync_base/endpoints/<new>/`,
  /// clear stale journal/pending state, and update `endpoint_identity.json`.
  /// Notes: Preserves exact `.sync_base/<module>.json` compatibility for the
  /// active endpoint (I2). When upgrading from a build without
  /// `endpoint_identity.json`, existing base snapshots are seamlessly adopted.
  Future<({bool switched, SyncEndpointIdentity? previous})>
  ensureEndpointNamespace(
    Directory appDir,
    SyncEndpointIdentity target,
    Iterable<String> moduleFileNames,
  ) async {
    final baseDir = await _baseDir(appDir);
    final identityFile = File(p.join(baseDir.path, _endpointIdentityFileName));
    final current = await readEndpointIdentity(appDir);

    if (current == null) {
      await atomicWriteString(
        identityFile,
        _prettyJson.convert(target.toJson()),
      );
      return (switched: false, previous: null);
    }
    if (current == target) {
      return (switched: false, previous: current);
    }

    // Archive active endpoint's base snapshots into endpoints/<oldFingerprint>/.
    final oldArchiveDir = Directory(
      p.join(baseDir.path, _endpointsDirName, current.fingerprint),
    );
    final newArchiveDir = Directory(
      p.join(baseDir.path, _endpointsDirName, target.fingerprint),
    );

    for (final name in moduleFileNames) {
      final activeBase = File(p.join(baseDir.path, name));
      if (await activeBase.exists()) {
        if (!await oldArchiveDir.exists()) {
          await oldArchiveDir.create(recursive: true);
        }
        final archived = File(p.join(oldArchiveDir.path, name));
        await atomicWriteString(archived, await activeBase.readAsString());
        await activeBase.delete();
      }
      final restored = File(p.join(newArchiveDir.path, name));
      if (await restored.exists()) {
        await atomicWriteString(activeBase, await restored.readAsString());
        await restored.delete();
      }
    }

    // Clear endpoint-specific in-flight metadata from the previous target.
    await clearJournal(appDir);
    await writePendingConflicts(appDir, const []);
    final lockFile = File(p.join(baseDir.path, 'upload_lock.json'));
    if (await lockFile.exists()) {
      await lockFile.delete();
    }

    final existingState = await readState(appDir);
    await writeState(
      appDir,
      PersistedSyncState(
        dirtyGeneration: existingState.dirtyGeneration,
        completedGeneration: existingState.completedGeneration,
        endpointId: target.fingerprint,
        healthState: SyncHealthState.idle,
      ),
    );
    await atomicWriteString(identityFile, _prettyJson.convert(target.toJson()));
    return (switched: true, previous: current);
  }

  /// Purpose: Invalidate stale sync journal and pending conflicts after a
  /// backup restore or ZIP import overwrote local data files.
  /// Inputs: [appDir], [reason].
  /// Returns: A future completing after cleanup.
  /// Side effects: Clears active journal, staging payloads, pending conflicts,
  /// and records a diagnostic event.
  /// Notes: Base snapshots remain intact unless cleared separately, preserving
  /// backup-restore tests and user choice (force upload vs merge).
  Future<void> invalidateAfterLocalReplace(
    Directory appDir,
    String reason,
    DateTime nowUtc,
  ) async {
    await clearJournal(appDir);
    await writePendingConflicts(appDir, const []);
    final state = await readState(appDir);
    await writeState(
      appDir,
      state.copyWith(
        hasPendingConflicts: false,
        hasUncertainWrites: false,
        clearLastError: true,
        clearNextRetryAt: true,
        healthState: SyncHealthState.pendingChanges,
      ),
    );
    await appendDiagnostic(
      appDir,
      SyncDiagnosticEvent(
        timestamp: nowUtc,
        event: 'LocalDataReplaced',
        detail: reason,
      ),
    );
  }

  /// Purpose: Append one privacy-safe diagnostic event to the bounded ring log.
  /// Inputs: [appDir], [event].
  /// Returns: A future completing after best-effort persistence.
  /// Side effects: Updates `.sync_base/sync_diag.jsonl` while capping line
  /// count to [maxDiagnosticEntries].
  /// Notes: Errors are swallowed so logging can never break synchronization.
  Future<void> appendDiagnostic(
    Directory appDir,
    SyncDiagnosticEvent event,
  ) async {
    try {
      final dir = await _baseDir(appDir);
      final file = File(p.join(dir.path, _diagnosticsFileName));
      final lines = <String>[];
      if (await file.exists()) {
        final existing = await file.readAsLines();
        lines.addAll(existing.where((line) => line.trim().isNotEmpty));
      }
      lines.add(jsonEncode(event.toJson()));
      if (lines.length > maxDiagnosticEntries) {
        lines.removeRange(0, lines.length - maxDiagnosticEntries);
      }
      await atomicWriteString(file, '${lines.join('\n')}\n');
    } catch (_) {}
  }

  /// Purpose: Read recorded diagnostic events oldest-first.
  /// Inputs: [appDir].
  /// Returns: List of parsed [SyncDiagnosticEvent] entries.
  /// Side effects: Reads `.sync_base/sync_diag.jsonl`.
  /// Notes: Skips any corrupted lines rather than failing.
  Future<List<SyncDiagnosticEvent>> readDiagnostics(Directory appDir) async {
    try {
      final file = File(
        p.join(appDir.path, _syncBaseDirName, _diagnosticsFileName),
      );
      if (!await file.exists()) return const [];
      final events = <SyncDiagnosticEvent>[];
      for (final line in await file.readAsLines()) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is Map<String, dynamic>) {
            events.add(SyncDiagnosticEvent.fromJson(decoded));
          }
        } catch (_) {}
      }
      return events;
    } catch (_) {
      return const [];
    }
  }
}

/// Purpose: Look up an enum value by name with a fallback default.
/// Inputs: [values], [name], [fallback].
/// Returns: Matching enum member or [fallback].
/// Side effects: None.
/// Notes: Internal helper for forward-compatible JSON decoding.
T _enumByName<T extends Enum>(List<T> values, String? name, T fallback) {
  if (name == null) return fallback;
  for (final value in values) {
    if (value.name == name) return value;
  }
  return fallback;
}
