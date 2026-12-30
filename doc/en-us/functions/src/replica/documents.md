# lib/src/replica/documents.dart

`_DocumentCommands` forwards `_document`, `_reviewRows` and `_projectSince` to the SQLite isolate without capturing the network session. `ReplicaExport` contains allowlisted documents and referenced images only.

`_Documents.document` reconstructs one registered module. `saveDocuments` compares canonical keys and values and commits changes with the outbox. `exportDocuments` takes one consistent view. `archiveDocuments` writes independent checkpoints or deltas and uses `_expire` to maintain the archive cursor after merging expired points. `projectImages` recreates the disposable display cache from verified blobs.

`verifyIncoming` validates the server baseline independently of local edits. `mergeConcurrent` can run explicitly registered synchronous domain rules. `normalizeMerged` applies related-module transformations. `_compatibleOrder` distinguishes independent additions from reordering, and `_repairOrder` derives membership from the actual selected records. `reconcileDocuments` and `applyReview` call `validateDocuments` before accepting a new view. Unresolved choices stay on disk and block publication.
