# lib/src/backup/backup_engine.dart

Manual, daily and protection backups use the same local timeline. The first point is a checkpoint. Later points store changed rows, explicit deletions and references to shared images. Existing standalone bundles are supported for recovery.

`BackupEngine` uses the supplied [ModuleTimeline](../replica/module_timeline.md), the workspace codec or one header per registered JSON document. An active SQLite workspace reads revisions directly. `loadSettings` ignores `incrementalBackupEnabled` and `saveSettings` removes it while preserving unrelated preferences.

## Declarations

| Declaration | Kind | Tier | Purpose |
|---|---|---|---|
| `BackupClock` | typedef | A | Supply the current local time; injectable for tests. |
| `RestoreResult` | class | A | Report restore success, write flag, and missing-image count. |
| `RestoreResult` | constructor | A | Create an immutable restore result. |
| `BackupInfo` | class | A | Describe one listed backup bundle. |
| `BackupInfo` | constructor | A | Create an immutable backup info entry. |
| `BackupInfo.displaySize` | getter | A | Format B/KB/MB identical to the apps. |
| `BackupEngine` | class | A | Create/list/restore/delete backups plus daily auto-backup. |
| `BackupEngine` | constructor | A | Bind storage, registry, and J-knobs. |
| `BackupEngine.loadSettings` | method | A | Read `autoBackupEnabled`/`backupRetentionDays` from config. |
| `BackupEngine.saveSettings` | method | A | Persist both keys, preserving unrelated config keys. |
| `BackupEngine._getBackupDir` | private method | A | Resolve/create `backups/`. |
| `BackupEngine._getBlobDir` | private method | A | Resolve the historical blob path without creating it. |
| `BackupEngine._parseStamp` | private static method | A | Strictly parse the filename stamp. |
| `BackupEngine.createBackup` | method | A | Capture or reuse a point and apply retention. |
| `BackupEngine.runAutoBackupIfNeeded` | method | A | Guarded once-per-day auto-backup. |
| `BackupEngine.listBackups` | method | A | List newest-first with corrupt flags and blob sizes. |
| `BackupEngine.getBackupModules` | method | A | Report module ids present in a bundle. |
| `BackupEngine._safeImageBasename` | private static method | A | Tolerant flat image-key sanitization (J17). |
| `BackupEngine._loadWebDavConfig` | private method | A | Load `webdav_config.json` for the I5 interplay. |
| `BackupEngine._saveWebDavConfig` | private method | A | Persist `webdav_config.json` atomically. |
| `BackupEngine._enableAutoSyncAfterUntouchedRestore` | private method | A | Best-effort auto-sync re-enable. |
| `BackupEngine.restoreBackup` | method | A | Validate-then-write restore with I5 auto-sync toggle. |
| `BackupEngine.deleteBackup` | method | A | Compact affected chains or remove a historical bundle. |
| `BackupEngine._cleanOldBackups` | private method | A | Age-based retention (0 = forever) via a light stamp/mtime listing. |
| `BackupEngine._collectUnreferencedBlobs` | private method | A | Conservative reference-counted blob GC. |

## Archive formats

New manifests use format 3 beneath `backups/timeline-v3/`. Each name is the SHA-256 of its contents. `BackupInfo.changedRecords` is null for existing `backup_*.json` files, which may reference blobs via `_imageRefs` or include base64 in `_images`.

## Retention

Deleting or expiring a point folds its changes into the next surviving child. The child becomes a checkpoint if its base was removed, or a delta from its closest remaining ancestor. The archive lock covers validation, publication and the SQLite cursor update. Reclaim only objects unused by all surviving points.

Keep the current point even when an unchanged capture reuses an older date. With a positive retention period `_cleanOldBackups` also expires historical bundles by filename date or modification time.

## Blob store and GC

After bundle deletion or expiration, the historical store under `backups/blobs/` keeps referenced blobs and files younger than `blobGcGrace`. Unreadable references stop collection. Timeline images have an independent store.

## Restore

`restoreBackup` validates every selected module payload through `DataModule.validate` before the
first write (K8), writes atomically via P2.4 helpers, and restores images from v2 blob references
or legacy v1 inline base64. Missing blobs increment `missingImages` without failing the restore.
Image keys are sanitized with tolerant `_safeImageBasename` (J17): bare basenames and
`images/<name>` keys are accepted; traversal, nesting, and absolute paths are rejected.

With `syntheticImagesModule` (J3), `getBackupModules` appends an `images` module id
when a bundle carries either image format, and image restoration is gated on that module being
selected. Otherwise images always restore.

## I5 auto-sync interplay

When `webdav_config.json` exists, is configured, and has `autoSync: true`, `restoreBackup`
disables auto-sync BEFORE the first file write. If the restore then fails with
`wroteAnything == false` (local data provably untouched), auto-sync is re-enabled best-effort; in
every other outcome it stays off. The workspace requires explicit approval to publish restored data.

## Auto-backup

`runAutoBackupIfNeeded` checks the daily preference and readable timeline headers. It coalesces concurrent checks and can retry after a failed capture. The host owns the cadence.

## 1.2.0 sync coordination

`restoreBackup` runs inside `SyncOperationCoordinator.forDirectory(appDir).runExclusiveAfterDraining`
so any in-flight auto-sync is cancelled and drained before disabling auto-sync or replacing local
files. When any file was written, stale sync journal entries and pending conflicts are invalidated
through `SyncJournalStore.invalidateAfterLocalReplace`.
