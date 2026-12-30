# Shared behavior and configuration

This page describes reusable engine contracts. Application module selections,
adapter implementations and integration history belong in application repositories.
See [invariants.md](invariants.md) for compatibility rules and
[functions/INDEX.md](functions/INDEX.md) for full API documentation. Section labels
retain the reference identifiers used by the API pages.

## A. WebDAV configuration and transport

Applications supply remote paths and credentials. The transport provides URL
normalization, Basic authentication and injectable request timeouts. Connection
checks accept 207 and 404. Configuration round trips preserve unknown keys.

## B. Upload locks

Remote `.lock` and local `.sync_base/upload_lock.json` state coordinate uploads.
Defaults are a 60-second TTL and 20-second heartbeat. Conditional lock writes use
ETags and do not retry; callers enforce strict `(clientId, token)` ownership,
server-clock-skew-aware expiry, monotonic lease checks, heartbeat lock-loss
abort, post-write verification when strong ETags are absent, and deferred
`.lock` cleanup on failed release (1.2.0).

## C. Directory parsing

PROPFIND parsing uses a namespace- and entity-aware multistatus XML parser
(`parsePropfindMultistatus`) checking `<resourcetype><collection/></resourcetype>`
and per-propstat HTTP statuses, with body-read timeout and a 4 MiB response cap.
Failure (`error`) and missing directory (`notFound`) remain distinguishable from
an empty listing.

## D. Retry policy

Transient failures and server errors receive at most two extra attempts with
1-second and 2-second backoff. Client errors and lock writes do not retry.
Uncertain write failures (timeouts, mid-transfer disconnects, 408/502/503/504)
reconcile remote content by SHA-256 before failing or retrying.

## E. Record merge

The generic three-way merge accepts domain callbacks, optional unknown-field
preservation, duplicate/empty ID rejection (`DuplicateRecordIdException`),
optional semantic `contentEquals` (catching clock rollbacks and key-order
differences), and optional strict `conflictOnNoBaseDivergence` /
`conflictOnDeleteModify` modes (defaulting to the pinned §E4 semantics below).
Domain-specific composite-key merges remain application-owned.

### E4. Record deletion semantics

| Scenario | Result | Conflict? |
|---|---|---|
| Deleted locally, remote unchanged in base | Excluded | No |
| Deleted locally, remote modified | Remote kept | No |
| Deleted remotely, local unchanged in base | Excluded | No |
| Deleted remotely, local modified | Local kept | No |
| Deleted both sides | Excluded | No |
| Added on one side without base | Included | No |
| Both added same ID without base | Latest modifiedAt; ties choose remote | No |

Modify wins over delete. Shared merge tests pin these semantics.

## F. Unknown JSON fields

Both schema-driven recursive preservation and flat unknown-field merging are
available. Applications supply schemas or model callbacks and decide whether
preservation occurs during merge or before upload.

## G. Sync orchestration

The ordered module registry supplies files, validation, merge, referenced images,
optional record counters, and transforms. Sync maintains endpoint-isolated base
snapshots, a persistent crash-recovery transaction journal, explicit pending
conflicts (persisted across restarts), mass-deletion/multi-module-404 guardrails,
mandatory validation across all paths, safe remote replacement (Nextcloud
Chunking NG v2 automatically on `/remote.php/dav/files/` endpoints and optional
staged `MOVE`), unified per-directory mutual exclusion across sync/finalize/
force/restore/import, and a sticky local-change signal. Finalization validates
complete user choices, re-downloads remote data, and re-merges if local or
remote changed during review. Force download validates every module before
writing with rollback on failure. Images synchronize additively with integrity
checks and failure tracking.

## H. Auto-sync scheduling

The scheduler handles start, resume, periodic, connectivity-restore, and
debounced-save triggers with dirty-generation tracking (`dirtyGeneration`/
`completedGeneration`), a 3-minute `maxDebounceWait` ceiling, epoch-safe `stop()`
and `drain()`, task-level exponential backoff honoring `Retry-After`, optional
persisted state, and per-listener exception isolation. Start, resume, and
periodic sync cancel pending save debounce. Applications supply resume and
periodic hooks, reload behavior, and backup triggers.

## I. Base snapshots

Preserve `.sync_base` formats and UTC timestamps. Unknown JSON fields survive
parse, merge and write. Paths and module contents remain application-owned.

## J. Backup

Manual, daily and protection backups use the same local timeline. The first point is a checkpoint. Later points store changed rows, explicit deletions and references to shared images. Existing standalone bundles are supported for recovery.

Historical bundles store raw module JSON and `_imageRefs`; legacy v1 uses `_images`.
Content-addressed blobs use reference-counted garbage collection, a default
10-minute grace and abort-on-unparseable behavior. Retention and daily backup
guards remain configurable. Restore validates selected modules before writing and
disables auto-sync before its first write. Optional synthetic `images` selection
controls image restore. Image keys accept bare names and `images/<name>`, while
rejecting nested, absolute and traversal paths. Probe limit defaults to 4 MiB.

## K. Atomic I/O and validation

Same-directory temporary files support validated atomic replacement. Optional
per-owner queues serialize writes without globally serializing unrelated files.
`DataModule.validate` supplies domain validation and typed file errors.

## L. Storage settings

Preserve `storage_config.json` keys including `autoBackupEnabled` and
`backupRetentionDays`. Daily backup does not persist a `lastBackupAt` key.
Application-specific settings migrations remain outside the package.

## M. ZIP transfer

Exports use registry files and flat `images/<basename>` entries. Import rejects
traversal and classifies entries before writing. Unknown-entry rejection, strict
UTF-8 decoding, validation before write and atomic writes default to true.
Archive naming and after-import actions are application-supplied.

## N. User-visible text

Keep shared engine errors compatible, subject to the accepted changes in
[invariants.md](invariants.md). Localized UI labels and data-derived conflict names
remain application-owned.

## O. Configuration boundaries

Applications inject storage roots, module registries, remote paths, domain merge
and validation callbacks, image references, transforms, archive naming and lifecycle
hooks. Transport timeouts, backup retention, blob grace, probe size and import
strictness have explicit defaults. Consult the per-file API pages for signatures.

## P. Integration documentation

Record selected modules, persistence adapters, domain policies and regression
results in the application's documentation. The library imposes no consumer list.

## Q. Verification

Unit tests and package-owned synthetic registry goldens verify engine behavior,
requests and formats. Validate wire compatibility and application regressions
before changing shared contracts.

## R. Privacy notice and endpoint security

Before sync is first enabled, applications show the shared notice and make no request
until the user confirms; declining stores nothing. The notice lists the application's
uploaded modules and optional content, the destination host, an encryption-at-rest
statement and the transport security from the secure-endpoint policy, with an extra
warning for plain HTTP to a public host. Acknowledgements are per device, carry the
notice version and are never synced, backed up or exported. Configured but
unacknowledged sync is reported as paused so applications keep pending data and show
the pause. The wire format, remote layout, `.lock` semantics and conflict handling are
unchanged.

## S. Secret channel

An application's API-key secrets file (name injected, for example `transcribe_secrets.json`) lives
in the app directory but is never a data module, so sync, backup and ZIP never touch it. After a
sync the exchange runs against the same server and remote directory, outside the engine `.lock`,
and only when the secure-endpoint verdict allows it; a refused endpoint makes no request in either
direction. Keys merge per key by `updatedAt`, last writer wins, with tombstones; the upload is
conditional on the downloaded ETag (or create-only), and a 412 triggers exactly one re-read and
re-merge, failing without upload if that read fails. Force upload and force download skip the merge
in their direction. The local read, merge and write share one in-app lock with key edits and make
no network call while it is held; unparseable content is renamed to
`<name>.unreadable-<UTC timestamp>`, and an I/O error is a typed failure that changes nothing.
Namespaces restrict which ids an application reads and writes.
