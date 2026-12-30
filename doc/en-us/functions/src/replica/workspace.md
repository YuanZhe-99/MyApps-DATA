# lib/src/replica/workspace.dart

Construct one `ReplicaWorkspace` per application with an app ID, module codec and `StorageAdapter`. `_active`, `protocolDirectory`, `_current`, `_open` and `_bindCodec` distinguish an inactive installation from a validated, bound SQLite store. `enabled` and `needsRecovery` check local state without contacting the server. Only unresolved conflicts or uncertain uploads require manual recovery. `getAppDir` isolates the sync journal. `readConfig` and `writeConfig` delegate ordinary preferences to the host.

`read` and `write` use registered file names as module identifiers. `transaction` stages related saves in `_DocumentBatch`, then `_exclusive` and `_save` commit at the expected revision. Exceptions discard the batch. The host model serializers still process a whole edited module. Unchanged records create no new history or traffic. `assets` and `profileDirectory` provide derived files for display and editing.

Pass `localChanges` to the lifecycle scheduler and consume `consumeChanged` once per reload. `accepts` checks the account and canonical endpoint. `synchronize` uses the bound dataset and respects `cancel`, conflict review and restore pauses. `export`, `archive` and `replace` serve backups and ZIP transfers. `approveRestore` clears only a reviewed pause. `close` drains transactions and releases the worker.
