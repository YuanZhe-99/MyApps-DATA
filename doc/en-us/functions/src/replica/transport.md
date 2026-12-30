# lib/src/replica/transport.dart

`_endpoint` fingerprints the canonical app root and account. `request(legacyRead: true)` allows GET only for a single validated name or flat image. All normal targets stay below `v2/`.

`_applicationRoot` preserves explicit empty and custom paths. `_Dav.endpoint` scopes state to the account and resolved collection. `request` disables redirects, bounds time and bytes, and returns `_Response` or a classified `ReplicaHttpException`. `_strong` rejects absent and weak validators.

`mkdir` tries the configured folder first. After HTTP 409 it can create missing parents within `remotePath`, stopping at the server URL. `put` performs one conditional write. `object` verifies binary transfers.

`beforeReplace` uses the monotonic age of the Nextcloud read, including HTTP 304, to separate a conditional replacement from the previous file modification by at least one second. Nextcloud can reuse an ETag for two writes in one second, even when file size changes. The interval includes time spent uploading objects. It adds no requests or idle delay. The original If-Match condition remains mandatory.

`probe` waits for both competing writes to a disposable file. Nextcloud can lock one or both writers with HTTP 423. If both are locked, the probe waits briefly and retries one writer once with its original condition. Nextcloud can also return HTTP 404 to the losing create request. Only a confirmed peer creation can proceed to verification in that case. Each phase requires exactly one success, a separate HTTP 412 for a duplicate create or stale replacement, and matching bytes with a strong ETag. Replacement must change the tag. A persistent lock or two successful writes stop setup. Cleanup covers a confirmed creation even when its peer fails. Data writes never use this retry. A probe cannot guarantee server durability. `tool/replica_probe_test.dart` accepts a disposable loopback server port through `REPLICA_DAV_PORT`.
