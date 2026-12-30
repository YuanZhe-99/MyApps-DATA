# lib/src/replica/timeline.dart

During one locked compaction, `_replay` can reuse the verified byte length of an image by digest. Preview and restore read and verify images independently.

`ReplicaTimeline.archive` publishes independent format 3 `RecoveryPoint` manifests. The first segment is a checkpoint. Subsequent segments hold changed record values and explicit deletions. After 64 segments another checkpoint starts a chain. Labels can name an unchanged revision. `list` reads manifests and `preview` validates a complete chain and its images.

`restore` rechecks the reviewed revision, calls the host's durable `disableAutoSync`, protects the preceding state and writes selected keys or the complete point as a new edit. Include dependent keys. After a restore, review the result before `approveRestore`. This operation does not turn the host's scheduler back on.

`_archive`, `_manifest` and `_replay` manage independent files. `_pack` and `_unpack` verify lineage and bound the raw and compressed payload to 64 MiB each. `_LimitedBytes.add` limits inflation before `close`.
