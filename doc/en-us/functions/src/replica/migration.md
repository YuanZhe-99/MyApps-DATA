# lib/src/replica/migration.dart

Optional `validateImport` callbacks can reject fields that a permissive legacy model would otherwise silently discard. They run before splitting and after reconstruction.

`ReplicaMigration` pairs the host's `ModuleRegistry` with `ReplicaLayout`. Each module lists collection fields and stable key columns. An empty column list indicates a dictionary. An empty module layout represents a singleton. `split` and `document` round-trip order and unknown fields, rejecting duplicate keys and broken references.

`importInto` validates a quiescent source twice, stages referenced images and commits into a fresh candidate. `fromDirectory` reads the allowlist, `fromBackup` supports legacy inline and blob-backed bundles, and `fromLegacyCloud` performs explicitly authorized reads only. An inaccessible source or observed lock aborts import. The host must drain writers, enforce its sensitive-field policy and review the candidate before publication. No automatic cloud scan or legacy deletion occurs.
