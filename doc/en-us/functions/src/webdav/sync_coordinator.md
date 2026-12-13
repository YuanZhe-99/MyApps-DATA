# lib/src/webdav/sync_coordinator.dart

Per-directory operation coordinator, cooperative cancellation tokens, configuration-epoch tracking,
per-file write serialization, and best-effort OS advisory process locking (added in 1.2.0).

## Declarations

The file documents 28 declarations across:

- `SyncOperationKind` (enum): `sync`, `finalize`, `forceUpload`, `forceDownload`, `backupRestore`,
  `zipImport`, `storageMigration`, `secretExchange`.
- `SyncCancelledException`: typed cancellation error with optional `reason`.
- `SyncCancellationToken`: cooperative cancellation signal with `isCancelled`, `reason`,
  `whenCancelled`, `cancel`, `throwIfCancelled`, `addListener`, `removeListener`.
- `SyncProcessLock`: non-blocking advisory OS lock on `.sync_base/process.lock` (`tryAcquire`,
  `release`).
- `SyncOperationCoordinator`: process-wide singleton registry keyed by canonical directory path
  (`forDirectory`, `resetForTesting`), exposing `isBusy`, `activeKind`, `configGeneration`,
  `bumpConfigGeneration`, `cancelActive`, `tryRunExclusive`, `runExclusiveAfterDraining`,
  `runModuleWrite`, `moduleGeneration`, and `recordLocalWrite`.

## Behavior

- Keying by canonical `appDir.absolute.path` (case-folded on Windows) allows `WebDavSyncEngine`,
  `BackupEngine`, and `ZipTransfer` instances sharing one storage folder to coordinate exclusively
  without changing any application facade constructor signature (invariant I7).
- `tryRunExclusive` rejects overlapping sync/finalize/force calls immediately and optionally holds
  `.sync_base/process.lock` across desktop processes.
- `runExclusiveAfterDraining` cancels any active sync, awaits drainage up to `drainTimeout`, bumps
  `configGeneration`, and executes local replacements (`restoreBackup`, `importZip`) safely.
- `runModuleWrite` serializes read-check-write commits per file name using `AtomicWriteQueue` so
  concurrent local saves cannot interleave with sync commits.
