# lib/src/webdav/sync_journal.dart

Persistent sync transaction journal, credential-free endpoint identity namespace isolation,
persisted conflict summaries, durable device-local sync health state, and privacy-safe diagnostic
ring logging under `.sync_base/` (added in 1.2.0).

## Declarations

The file documents 46 declarations across:

- Enums: `SyncErrorCategory`, `SyncHealthState`, `SyncModulePhase`.
- Hash helpers: `sha256Hex`, `sha256BytesHex`.
- Value types: `SyncEndpointIdentity`, `SyncModuleCheckpoint`, `SyncJournalEntry`,
  `PersistedPendingConflict`, `PersistedSyncState`, `SyncDiagnosticEvent`.
- Store: `SyncJournalStore` (`readJournal`, `writeJournal`, `clearJournal`, `writeStagedPayload`,
  `readStagedPayload`, `clearStaging`, `readPendingConflicts`, `writePendingConflicts`,
  `readState`, `writeState`, `updateState`, `readEndpointIdentity`, `ensureEndpointNamespace`,
  `invalidateAfterLocalReplace`, `appendDiagnostic`, `readDiagnostics`).

`updateState` queues each read and replacement together across store instances in one isolate.
The scheduler updates only the fields it owns. `writeState` retains newer generation counters
when the engine completes a request that began before a local edit.

## On-disk layout (`.sync_base/`)

All files stay device-local under `.sync_base/`, never sync to WebDAV, never enter backups or ZIP
exports, and migrate automatically with `migrateStorageContents` (invariant I2):

- `sync_journal.json`: active transaction checkpoints (`planned`, `localStaged`, `uploading`,
  `uncertainWrite`, `remoteCommitted`, `committed`, `conflict`, `failed`) and deferred lock
  release markers; deleted on clean completion.
- `staging/<fileName>.staged`: staged merged payloads written prior to commit; cleared on clean
  completion.
- `pending_conflicts.json`: unresolved conflict IDs and snapshot digests surviving app restarts.
- `sync_state.json`: durable dirty/completed generations, sync timestamps, health state, and
  pending image queues.
- `endpoint_identity.json` and `endpoints/<fingerprint>/`: active endpoint fingerprint (derived
  from normalized server URL, username, and remote path — never password) and archived base
  snapshots when switching servers/accounts/paths. Pre-1.2.0 bases are seamlessly adopted.
- `sync_diag.jsonl`: bounded ring buffer (default 200 lines) of scrubbed UTC diagnostic events
  containing no credentials, URLs, API keys, or user payload text.
