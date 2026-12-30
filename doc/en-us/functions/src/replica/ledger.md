# lib/src/replica/ledger.dart

A managed ledger receives its application codec when opened. `edit` permits a `review` to resolve conflicts and adjust dependent collection indexes together. A failed validator or stale revision leaves both the cursor and local data unchanged.

`_Ledger.open` checks application identity and schema, takes the writer lock and selects WAL, FULL and foreign keys. `transaction` rolls back a failed synchronous group. `close` releases the connection and lock.

`edit` updates the current values and `record` appends the revision and after-images. A generated dirty index compares each current value to its last observed remote value. `row`, `revision`, `status`, `snapshot`, `conflicts`, `get` and `set` serve worker commands. `_Rows` and `_key` index canonical values by scoped identity.

`stageImage` and `image` share `_publish` and `_verified` with the archive. Unpublished objects and history are retained. Hosts must plan storage capacity before enabling this engine.
