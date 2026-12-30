# lib/src/replica/transport.dart

`_endpoint` fingerprints the canonical app root and account. `request(legacyRead: true)` allows GET only for a single validated name or flat image. All normal targets stay below `v2/`.

`_applicationRoot` preserves explicit empty and custom paths. `_Dav.endpoint` scopes state to the account and resolved collection. `request` disables redirects, bounds time and bytes, and returns `_Response` or a classified `ReplicaHttpException`. `_strong` rejects absent and weak validators.

`mkdir`, `put`, `probe` and `object` implement setup, exclusive creation, conditional replacement and checked binary transfer. A failed probe prohibits publication. It cannot guarantee server durability. Test the actual deployment under concurrent writes and interruption before enabling it. `tool/replica_probe_test.dart` accepts a disposable loopback server port through `REPLICA_DAV_PORT`.
