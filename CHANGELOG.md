# Changelog

## 1.5.0 - 2026-12-30

- Use one local backup timeline for manual, scheduled and pre-restore captures. Reuse unchanged points and keep existing standalone bundles readable. Remove the format selector and standalone bundle writer.
- Fold deleted or expired points into the next retained snapshots. Verify replacement chains and images before retiring the originals, preserve timestamps and advance the SQLite archive cursor. Reuse image verification within a single locked cleanup.
- Present one WebDAV setup flow. Require an active library for ordinary synchronization, keep manual recovery for unfinished file operations and reject forced overwrites on workspace-backed connections.

## 1.4.2 - 2026-12-30

- Preserve complete ordered lists when a declared grouping key repeats. Keep strict checks for unique record IDs and match extension fields to the correct occurrence.
- Check outstanding legacy work before preview and again at confirmation. Verify the reviewed documents and images without running application validators in a background isolate.
- Allow hosts to pause background updates while reviewing data. Keep choices during contention, refresh stale previews without repeating a recent server probe and rediscover the library after an interrupted publication.

## 1.4.1 - 2026-12-30

- Handle temporary Nextcloud file locks during WebDAV v2 setup and joining. Verify exclusive creation, stale write rejection, strong ETags and file contents before publishing.
- Prevent same-second Nextcloud ETag reuse during both server checks and conditional updates. Count object upload time towards the interval and keep idle sync at one request.
- Create missing parent folders within a custom path after HTTP 409. Report setup failures with the step, HTTP status and localized recovery guidance.

## 1.4.0 - 2026-12-30

- Add a consent-gated setup and review flow for first publication, optional read-only legacy import and joining an existing WebDAV v2 library.
- Bind registered documents and images to a local SQLite workspace. Group related saves in one revision and publish only changed rows. Validate remote records before advancing the cursor.
- Reconcile interrupted requests, expose unresolved conflicts, keep local backups and ZIP transfer on the active store, and require approval to sync restored data.
- Isolate credentials, pending changes and protocol objects from legacy automatic and forced synchronization. Servers must pass conditional creation and replacement checks.

## 1.3.0 - 2026-12-29

- Add opt-in local incremental backups, shared recovery points, date grouping, format filters and protection before restore. Keep legacy bundles and image storage readable.
- Preserve scheduler progress across restarts, serialize state updates and honor server retry delays. Retry failed daily backups on the next trigger.
- Add separate SQLite record, migration and conditional WebDAV APIs for explicitly selected candidates. Existing file synchronization keeps its original remote paths and lock semantics.
- Move settings and privacy controls to `material_ui` and adapt action layouts to narrow panes and large text.

## 1.2.0 - 2026-12-13

Auto-sync stability, crash recovery, conflict safety, and transport hardening (inspired by
Nextcloud-MyGo's sync reliability patterns). Full backward compatibility with existing builds,
remote WebDAV layout, `.lock` schema, local formats, and consumer facades (I1–I10); all 36 golden
fixtures remain byte-identical.

Highlights

- **Unified operation coordination & cancellation (`lib/src/webdav/sync_coordinator.dart`)**:
  - `SyncOperationCoordinator` serializes `sync`, `finalizePendingSync`, `forceUpload`,
    `forceDownload`, `BackupEngine.restoreBackup`, and `ZipTransfer.importZip` per canonical
    storage directory without changing any app facade signature (I7).
  - `BackupEngine.restoreBackup` and `ZipTransfer.importZip` cancel and drain active syncs before
    writing and invalidate stale sync journals/pending conflicts afterwards.
  - Added `SyncCancellationToken`, `SyncCancelledException`, configuration-epoch tracking
    (`configGeneration`), per-module write serialization (`runModuleWrite`), and best-effort OS
    advisory process locking (`.sync_base/process.lock`).
- **Persistent sync journal, endpoint isolation & diagnostics (`lib/src/webdav/sync_journal.dart`)**:
  - `SyncJournalStore` persists active transactions (`.sync_base/sync_journal.json`), staged merged
    payloads (`.sync_base/staging/`), unresolved conflict summaries
    (`.sync_base/pending_conflicts.json`), device-local sync health & dirty generations
    (`.sync_base/sync_state.json`), and a privacy-safe bounded diagnostic ring log
    (`.sync_base/sync_diag.jsonl`).
  - `SyncEndpointIdentity` isolates `.sync_base/<module>.json` snapshots across server/account/path
    switches under `.sync_base/endpoints/<fingerprint>/` while adopting pre-1.2.0 bases seamlessly.
- **Safe remote replacement & uncertain-write reconciliation (`WebDavClient` / `WebDavSyncEngine`)**:
  - `SafeUploadStrategy.nextcloudChunkingAuto` (default) automatically uses Nextcloud Chunking NG v2
    (`MKCOL /dav/uploads/<user>/<id>`, `PUT`, atomic `MOVE`) when replacing existing non-empty files
    on `/remote.php/dav/files/<user>` endpoints, with automatic fallback if unsupported;
    `SafeUploadStrategy.stagedMove` provides sibling temp+`MOVE` replacement for generic WebDAV.
  - Uncertain write failures (timeouts, mid-transfer disconnects, HTTP 408/502/503/504) are
    persisted in the journal and reconciled via remote SHA-256 verification before retrying or
    failing.
  - Optional `conditionalDataUploads` (`If-Match`/`If-None-Match` with automatic HTTP 412 re-merge)
    and `conditionalImageUploads` (`If-None-Match: *` collision check).
  - Owned `http.Client` instances are reused per session, closed in `finally`, and actively aborted
    on cancellation or request timeout.
  - Proper namespace-aware PROPFIND XML parsing (`parsePropfindMultistatus`) with body-read timeout
    and 4 MiB response cap, safe URI segment encoding (`buildRequestUri`), HTTP `Date` clock-skew
    adjustment, and `Retry-After` / error taxonomy (`SyncErrorCategory`).
- **Lock-lease ownership, conflict re-merge & data guardrails (`WebDavSyncEngine`)**:
  - Strict `(clientId, token)` lock ownership blocks even same-`clientId` active foreign sessions;
    lock heartbeat loss aborts in-flight uploads immediately; monotonic stopwatch detects
    sleep/suspend lease expiry; weak-ETag lock writes perform post-write ownership verification;
    failed `.lock` DELETE defers cleanup in the journal.
  - `finalizePendingSync` enforces complete user choices, joins unified mutual exclusion, and
    re-merges if local or remote changed while conflict dialogs were open (preserving newly added
    records and aborting if a conflicted record itself mutated again).
  - Mandatory `DataModule.validate` runs across all sync, finalize, force-upload, and two-phase
    force-download paths; `forceDownload` validates every module before touching disk with rollback
    on write failure.
  - `MassDeletionPolicy` blocks sudden empty remote datasets, abnormal mass deletions, and
    multi-module remote 404 disappearances; corrupted `.sync_base` snapshots abort safely instead
    of falling back to no-base LWW.
  - Image sync rejects empty downloads, re-downloads zero-byte local files, supports optional magic
    header validation (`validateImageHeaders`), distinguishes 404 vs 5xx listing errors in
    `forceUpload`, and tracks failed images for compensation.
  - Optional `onCreateRecoveryPoint` hook fires before high-risk operations.
- **Auto-sync scheduler hardening (`AutoSyncScheduler`)**:
  - Dirty-generation tracking (`dirtyGeneration` / `completedGeneration`) ensures saves during an
    in-flight sync always trigger one coalesced follow-up sync.
  - Bounded `maxDebounceWait` (default 3m) prevents continuous writes from starving sync.
  - Optional persistent state storage, `stop()` epoch cancellation (`onCancelSync`), `drain()`,
    task-level exponential backoff honoring `Retry-After`, `notifyNetworkRestored()` /
    `connectivityStream` with flap debounce, and per-listener exception isolation.
- **Merge & secret-channel hardening**:
  - `mergeRecords` rejects duplicate/empty IDs (`DuplicateRecordIdException`), adds
    `canonicalJsonValue`/`canonicalJsonEncode`, supports semantic `contentEquals` (catching clock
    rollbacks), and optional strict `conflictOnNoBaseDivergence` and `conflictOnDeleteModify`
    (`RecordDeletionConflict`).
  - `SecretExchange` closes owned HTTP clients and adds opt-in `rejectUnparseableRemote` and
    `requireStrongEtagOnUpdate` fail-closed guards.

## 1.1.0 - 2026-10-06

WebDAV first-enable privacy notice support. No wire-format, remote-layout, `.lock` or
conflict-handling change; every golden fixture is unchanged.

- `evaluateEndpointSecurity(Uri, {trustedHosts})` / `evaluateEndpointUrl(String, {trustedHosts})`:
  app-neutral secure-endpoint policy returning an `EndpointVerdict` (named `EndpointReason`,
  `EndpointSecurity` transport class, `allowed`). The rule table is unchanged from the existing
  API-key sync rule; its test vectors are ported.
- `WebDavPrivacyAcknowledgement`, `needsAcknowledgement`, `webDavPrivacyStatus` and
  `WebDavPrivacyAcknowledgementStore`: per-device, versioned acknowledgement through injected
  callbacks or a `storage_config.json` key. Configured but unacknowledged sync reports
  `syncPaused` so applications keep pending data and show the pause.
- `MyAppsWebDavPrivacyNotice`, `showMyAppsWebDavPrivacyNotice` and
  `MyAppsWebDavSyncPausedBanner`: shared notice with application-supplied inventory, labels,
  destination, encryption statement and endpoint verdict, plus an extra insecure-HTTP warning.
- Generic API-key secret channel (`lib/src/secrets/`): `SecretsDocument`/`SecretEntry` with
  `mergeSecretsDocuments` (per-key last-writer-wins by `updatedAt`, tombstones, tie to remote) and
  `encodeSecretsDocument`, byte-compatible with MyTranscribe's `transcribe_secrets.json`;
  `SecretStore` (app-injected file name, declared namespaces, in-app lock, unparseable content
  renamed to `<name>.unreadable-<UTC timestamp>`, `SecretsUnreadableException` for I/O errors);
  `SecretExchange` (`sync`/`forceUpload`/`forceDownload`, gated by `evaluateEndpointUrl` in both
  directions, ETag-conditional upload with one re-read and re-merge on 412). The secrets file is
  never a data module. No `WebDavClient` change was needed.
- `EndpointReason.easytier` names `*.et.net` hosts (EasyTier); MyTranscribe's equivalent value was
  mislabelled `zerotier`. `normalizeTrustedHostEntry` validates a typed trusted host, and
  `showMyAppsTrustedHostWarning` requires an explicit risk acknowledgement before an application
  adds a plain-HTTP public host to the device's trusted list.

## 1.0.5 - 2026-10-05

Shared WebDAV connection fields and save/test, manual/force sync, auto-sync and
disconnect controls. Applications retain operations and domain-specific content.

## 1.0.4 - 2026-10-05

Shared data action tiles and daily-backup/retention settings presentation with
injected application labels, routes and persistence. Engine formats are unchanged.

## 1.0.3 - 2026-09-28

Maintenance release: correctness and performance fixes, with no wire-format or on-disk format
change. Every golden fixture is byte-identical.

Fixes

- `AutoSyncScheduler`: the `_syncing` guard is now taken before the `isAutoSyncActive()` await.
  Two triggers arriving while the config gate was pending could both run a sync and record a bogus
  failure status. A gate answering "inactive" releases the guard immediately.
- `WebDavClient.withLockHeartbeat` now awaits a refresh that is still in flight before returning,
  so it cannot re-create the remote `.lock` after the caller has released it. Refresh errors are
  still swallowed.
- Downloaded images are written with `atomicWriteBytes` (normal sync and force download), so an
  interrupted download can no longer leave a truncated image that is later mistaken for a valid
  local copy.
- `BackupEngine.createBackup` no longer returns `null` for a backup it just wrote when retention
  cleanup fails. `_cleanOldBackups` is wrapped separately and now uses a light directory listing
  (filename stamp, else mtime) with per-file error isolation, so expired corrupt bundles are also
  removed and one undeletable file no longer stops the pass.
- Atomic-write temporary names carry a per-process sequence number
  (`.tmp-<microseconds>-<seq>`), so concurrent writes to one destination cannot share a temp file.

Performance

- Status-only responses (connection probe, `MKCOL`, non-207 listings) are drained through a new
  private `WebDavClient._drainBody` (10s cap, errors swallowed) so the connection is released.
- Removed redundant copies: image upload bytes (`Uint8List.fromList`) and ZIP import entry
  contents (`List<int>.from`).
- `JsonPreservation.preserve` copies each map level shallowly after one initial deep copy; a
  byte-equality fixture and a no-aliasing test pin the unchanged output.

Housekeeping

- MyTranscribe is documented as the fifth consumer (README, AGENTS.md, architecture,
  `pubspec.yaml` description, `tool/bump_shared.ps1` default app list).
- Tests: removed the smoke scaffold and low-value constructor/getter tests; table-driven the
  merge change-detection and deletion matrices, unknown-field merge cases, scheduler status cases,
  and sync-progress tests. New tests cover each fix above.

## 1.0.2 - 2026-09-03

Fixes data corruption when a downloaded data file contains non-ASCII text.

`WebDavClient.download` read `response.body`, which `package:http` decodes as latin1 whenever the
response carries no charset - the common case for `application/json` and
`application/octet-stream` on WebDAV servers. It now decodes `response.bodyBytes` as UTF-8. A body
that is not valid UTF-8 throws inside the existing guard and is reported as a download failure,
which is safer than writing mojibake to disk.

The three existing apps store ASCII record ids and never saw this. MyNihongo keys every progress
record by kana, so its first golden-transcript run caught it: a downloaded id came back mojibake,
and force download replaced good local data with the corrupted text.

## 1.0.1 - 2026-07-25

Adds `migrateStorageContents`, used by all three apps when the user changes the custom storage path.

The apps each migrated an **enumerated list** of data files, which had drifted from what they
actually store. Changing the storage folder stranded `images/`, `.sync_base/`, `backups/`, and — in
MyAnime and MyDevice — `webdav_config.json`. The worst consequence was silent: losing `.sync_base/`
means the three-way merge has no base snapshot, so a record deleted on another device is treated as
"new locally" and **re-uploaded**, resurrecting deletions across every device with no error shown.

The helper is deliberately allowlist-free: it moves everything in the folder except
`storage_config.json` (which must stay put because it holds the path). A data file added in a future
release migrates automatically, so the list cannot drift again — the property is pinned by a test.

Safety properties, each covered by a test: copy-then-delete so a failure leaves a duplicate rather
than a hole; existing destination files win *and* their source copies are left in place rather than
discarded on a guess; per-entry failures are collected and returned instead of aborting the rest;
cleanup only ever removes empty directories, never recursive-deletes.

## 1.0.0 - 2026-07-25

First stable release. No engine code changed since `0.9.0` — this tag marks the surface as **proven
by integration**: all three apps (MyAnime, MyDay, MyDevice) now consume the package, shipped on it in
their `v1.3.0` releases with green CI on all five platforms, and the old-build/new-build WebDAV
interop gate passed against a real server.

Integration outcome: ~7,700 lines of duplicated engine code removed across the three apps
(MyAnime 2,038 / MyDevice ~2,000 / MyDay 3,635), with every existing app test passing unmodified —
the facade approach held.

- `AGENTS.md` rewritten to contain only agent instructions. Everything describing what the code is or
  does now lives in `doc/en-us/`, with an explicit reading order (docs → comments → code) and a
  "docs are the primary artifact" maintenance rule.
- `doc/en-us/architecture.md` and `doc/en-us/README.md` updated for the completed state, including
  the per-app integration outcome and which app-specific behaviors deliberately stayed app-side.

## 0.9.0 - 2026-07-24

Pre-integration release: the complete shared engine surface (extraction Phase 2,
tasks P2.1-P2.10 of the extraction). No app consumes it yet; Phase 3 wires the submodule and the
per-app facades.

- Added the P2.10 package golden suite: 36 package-owned fixtures replay the
  ten P0.2 WebDAV scenarios plus backup-v2 bundle and ZIP-export formats for
  synthetic MyAnime (1 module), MyDay (5 modules), and MyDevice (4 modules)
  registries. Deterministic client IDs, clocks, lock timing, fake WebDAV state,
  record/verify mode, app file order, remote paths, image-reference placement,
  backup keys, and archive prefixes make the fixtures suitable for CI.
- CI's unfiltered `flutter test` step is explicitly named as the unit-and-golden
  gate. The package fixtures preserve P0.2 request topology while recording the
  shared engine's intentional conflict-finalize remote re-download.

- Added `AutoSyncScheduler`, `AutoSyncResult`, and the `AutoSyncPredicate`/
  `AutoSyncRunSync`/`AutoSyncConsumeLocalDataChanged`/`AutoSyncSideEffect` hooks
  under `lib/src/sync/` (feature-matrix §H): `WidgetsBindingObserver` lifecycle
  (resume-only), 30s trailing-edge save debounce, 15min periodic timer,
  `requestSyncNow`, the `_syncing` silent-skip guard, in-memory status
  (`lastSuccessAt`/`lastFailureAt`/`lastError`/`hasPendingConflicts`), reload
  and status listener fan-out, and `recordSyncResult`/`recordFinalizeResult`.
  App-specific differences survive as hooks: `onPeriodicTick` (MyAnime/MyDevice
  daily backup; MyDay null per H5) and `onResume` (H6 side-effect bundles).
  Launch/periodic/resume are unified on canceling a pending debounce before
  syncing immediately (MyAnime's behavior).
- Added `fake_async` as a dev dependency for timer-based scheduler tests.

- Added `ZipTransfer`, `ZipClock`, and `ZipAfterImportHook` under
  `lib/src/data/` (feature-matrix §M): registry-driven export of module data
  files plus flat `images/<basename>` entries (never config/`.sync_base/`/
  `backups/`), per-app `archiveNamePrefix` (`myanime_export_`, `myday_backup_`,
  `mydevice_export_`), fixed `yyyyMMdd_HHmmss` naming and `flush: true`, and a
  two-phase import standardized on MyDay's strict semantics (`p.url.normalize`
  + traversal rejection, containment check). Per-app leniency is preserved via
  knobs `rejectUnknownEntries` (M7), `strictUtf8` (M8), `validateBeforeWrite`
  and `atomicWrites` (M9, validator = `DataModule.validate`), plus the optional
  `onAfterImport` hook (M10).
- Added focused P2.8 tests covering export entry lists/prefixes/skips,
  round-trip import, overwrite semantics, traversal/unknown/nested-entry
  rejection vs lenient skipping, strict vs tolerant UTF-8,
  validation-before-write atomicity, plain write mode, decoder leniency, and
  the after-import hook.

- Added `BackupEngine`, `BackupInfo`, `RestoreResult`, and `BackupClock` under
  `lib/src/backup/` (feature-matrix §J): v2 bundle creation (`_backupFormat` +
  per-module raw JSON strings + `_imageRefs`; no `createdAt`/`modules`), sha256
  content-addressed blob store with exists-check dedup, reference-counted GC
  (10-minute grace, abort-on-unparseable), age-based retention (0 = forever),
  corrupt-bundle flagging with 4 MiB probe cap, re-entrancy-guarded daily
  auto-backup with corrupt-doesn't-count retry, and validate-before-write
  v1/v2 restore returning `RestoreResult{ok, wroteAnything, missingImages}`.
- Restore implements the I5 safety rule inside the engine: when the persisted
  WebDAV config is configured with `autoSync: true` it is disabled before the
  first file write and re-enabled only when the restore failed without writing
  anything. Per-app differences are constructor knobs: `syntheticImagesModule`
  (J3, MyDevice), `blobGcGrace` (J9), and `probeMaxBytes` (J12); image-key
  sanitization is standardized on MyDevice's tolerant basename form (J17).
- Added `DataFileValidationException` to `lib/src/modules/data_module.dart`
  (feature-matrix §K8) as the shared typed validation failure for
  `DataModule.validate` callbacks.
- Added focused P2.7 tests covering bundle shape, blob dedup/GC/grace,
  retention, listing/probing, module selection, v1/v2 restore, sanitizer
  rejection, synthetic images gating, I5 toggle outcomes, auto-backup cadence,
  and settings persistence.

- Added `StorageAdapter`, `DataModule`, `ModuleRegistry`, app-neutral conflict/
  pending contracts, and `WebDavSyncEngine`. The engine implements config/base/
  client-ID persistence, interrupted upload recovery, remote lock acquire/
  refresh/heartbeat/release, ordered raw fast paths and module merges, one-time
  concurrent local re-read, conflict finalization, sticky local-change signals,
  additive referenced-image sync, and force upload/download.
- Expanded the fake WebDAV server to retain MKCOL-created empty collections and
  added focused P2.6 tests for file-state branches, transforms and real schema
  preservation, lock takeover/resume/412, base timing, pending/finalize,
  image-order/listing behavior, force operations, progress, and operation guard.
- Added `WebDavClient`, `WebDAVConfig`, `WebDAVUploadLock`, `UploadSession`,
  `RemoteFile`, and `RemoteFileStatus` under `lib/src/webdav/`: pure WebDAV
  transport (PROPFIND/MKCOL/GET/PUT/DELETE verbs, HTTP Basic auth, URL
  normalization), I3 retry policy (2 extra attempts, 1s/2s backoff, 5xx-only),
  remote upload-lock primitives (read/write/delete `.lock` with `If-Match`/
  `If-None-Match` preconditions and `retries: 0`), lock-heartbeat mechanism,
  and the discriminated `RemoteFile` download result (found/notFound/error).
  All TTL/heartbeat/timeout/backoff knobs are injectable with fixed defaults.
- Added `atomicWriteString`, `atomicWriteBytes`, and `AtomicWriteQueue` under
  `lib/src/storage/`: same-directory tmp-then-rename replacement, `flush: true`,
  best-effort temp cleanup, destination-aware `FileSystemException`, and
  failure-resilient per-owner write serialization.
- Added the generic JSON unknown-field preservation engines under
  `lib/src/json/`: the schema-driven `JsonPreservation` (MyDay style) and the
  flat-map `unknownJsonFields`/`mergeUnknownJsonFields`/`jsonValueEquals`
  helpers (MyDevice style).
- Added the generic three-way record merge engine under `lib/src/merge/`:
  `mergeRecords<T>`, `RecordConflict<T>`, `RecordMergeResult<T>` (MyDevice
  superset signature with optional `mergeUnknownFields`).
- Exported both P2.2/P2.3 APIs from `lib/myapps_data.dart` and added focused
  unit tests (deletion matrix, identical-content suppression, autoResolve,
  schema round-trips, flat-map three-way merge).
- Added the byte-identical shared `SyncPhase`, `SyncProgress`, and
  `SyncProgressListenable` API under `lib/src/webdav/`.
- Added the byte-identical, reference-counted `SyncWakeLock` helper under
  `lib/src/sync/`, including ownership-safe wake-lock behavior.
- Exported both P2.1 APIs from `lib/myapps_data.dart` and added focused unit tests.
- Package scaffold: pubspec, lint config, CI (analyze + test), AGENTS.md/README,
  GPL-3.0 license, and smoke test.
