# lib/src/replica/migration.dart

`allowEmpty` permits an explicitly selected fresh local installation. Legacy cloud import uses bounded, read-only, non-redirecting requests. `concurrentMerges` enables selected synchronous domain merges, while `afterMerge` reads related documents at the same revision.

`fromLegacyCloud` reports `legacyBusy` for a lock and `legacyEmpty` when every registered module is absent. The caller can retry or explicitly choose the local source.

Optional `validateImport` callbacks can reject fields that a permissive legacy model would otherwise silently discard. They run before splitting and after reconstruction.

`ReplicaMigration` pairs the host's `ModuleRegistry` with `ReplicaLayout`. Each module lists collection fields and stable key columns. An empty column list indicates a dictionary. An empty module layout represents a singleton. `split` and `document` preserve order and unknown fields. Duplicate record keys and broken references stop conversion by default.

For a list whose key is a grouping value, the host may declare `inlineOnDuplicate`. When that value repeats, `split` keeps the entire ordered list in the existing header fields. Each item still needs a valid key. Unique lists keep their original row IDs. No other collection changes its representation. Readers reconstruct both forms without rewriting the source.

`importInto` validates a quiescent source twice, stages referenced images and commits into a fresh candidate. `fromDirectory` reads the allowlist, `fromBackup` supports legacy inline and blob-backed bundles, and `fromLegacyCloud` performs explicitly authorized reads only. An inaccessible source or observed lock aborts import. The host must drain writers, enforce its sensitive-field policy and review the candidate before publication. No automatic cloud scan or legacy deletion occurs.
