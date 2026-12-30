# lib/src/replica/replica.dart

`ReplicaWorkspace` owns the live application binding. Use its `transaction` boundary for related module saves and subscribe to `localChanges` to debounce automatic sync.

`Replica.open` starts a local SQLite writer in a dedicated isolate. Supply a stable `appId` and a new local directory for each binding. Never place the active database in a network mount or copy an open WAL database. `close` drains queued commands after sync or restore finishes.

`ReplicaKey` combines module and ID. `ReplicaValue` is a complete JSON object. A null entry in `ReplicaChanges` deletes a record. `read`, `snapshot` and `status` return detached values. `commit` accepts a reviewed `expectedRevision` to prevent stale writes. One call groups dependent edits across modules. `conflicts` shows ancestor, local and remote candidates. `resolve` requires the review revision.

`stageImage` verifies immutable bytes. Commit its returned value at `Replica.imageKey(name)` with the related data. `readImage` checks length and checksum. `_checkName`, `_encode` and `_decode` constrain storage inputs. `_serve`, `_run`, `_guard` and `_edit` serialize commands and emit local notifications only after commit.
