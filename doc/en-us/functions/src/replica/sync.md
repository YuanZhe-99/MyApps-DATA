# lib/src/replica/sync.dart

`sync(createOnly: true)` reports `ReplicaSetupIssue.remoteChanged` if another device has registered the library. The wizard checks registration again and opens the joining flow without replacing the winning root.

`discover` reads only the registration. `createOnly` rejects a competing winner, `expectedDataset` detects a changed identity and `pullOnly` stages a remote snapshot without sending local differences. Managed acceptance validates the new remote baseline before updating any row.

`_round` calls `beforeReplace` after object uploads to avoid a same-second Nextcloud ETag collision on `CURRENT.json`. The observed validator is retained during the wait. A competing change still requires reconciliation, and a repeated validator cannot acknowledge a write.

`ReplicaSync` requires a current authorization callback. `probe` tests the configured application collection. `sync()` joins or updates the existing registration. Only `sync(initialize: true)` may register a reviewed candidate. `scheduler` produces a stopped lifecycle scheduler with save debounce, a one-minute minimum interval and no automatic registration.

`_session`, `_prepare` and `_register` isolate app paths, probe preconditions, upload and verify a complete candidate, then exclusively create `v2/ROOT.json`. `_identity`, `_descriptor` and `_segments` validate version metadata. `_round` and `_upload` transfer objects before replacing `CURRENT.json` with a strong precondition. Each manifest retains the most recent receipt per writer. The index folds into a checkpoint after 32 segments.

`_Publication.cursor`, `freeze` and `accept` preserve `_Cursor` and `_Batch` across interruption. `_ReplicaTransport` forwards `_cursor`, `_freeze`, `_accept`, `_blob` and `_inflate` to the worker. Joining retains divergent local-only records for review. Unresolved conflicts conservatively block outbound publication until resolved. Host-specific semantic merging and case-by-case deletion approvals belong above this API.
