# lib/src/modules/data_module.dart

App-neutral module descriptors, merge outcomes, opaque conflicts, and the ordered registry that
replaces every hardcoded per-app data-file list.

## Declarations

The file documents 22 declarations: six callback typedefs, `DataFileValidationException`,
`ModuleWriteReason`, `ModuleUploadContext`, `ModuleConflict`, `ModuleMergeOutcome`, `DataModule`,
`ModuleRegistry`, their constructors, `DataFileValidationException.toString`, and
`ModuleMergeOutcome.resolve`.

## `DataFileValidationException`

Typed validation failure carrying
`fileName` and `message`. Apps are encouraged to throw it from `validate` callbacks so backup
restore (P2.7) and ZIP import (P2.8) failures name the failing module file; any thrown value
aborts validation-before-write regardless of type.

## `DataModule`

Each descriptor supplies:

- `fileName`: persisted local/remote name, such as `anime_data.json`; never renamed.
- `moduleId`: persisted backup module key; never renamed.
- `validate`: app model parser for validation-oriented engines. P2.6 deliberately retains current
  sync compatibility: direct remote-only copies are raw and force download is syntax-only.
- `merge`: async-capable callback called only when local and remote both exist and raw strings
  differ. Missing-side and raw-equal branches never normalize the payload through app models.
- `postMergeTransform`: optional async transform after conflict-free merge and conflict resolution.
  Applications can use it for domain migrations after resolution.
- `preUploadTransform`: optional final transform with base/local/remote context, for example
  calling `JsonPreservation`; model-level preservation may not need it.
- `referencedImages`: optional app parser returning image basenames.
- `recordCount`: optional `ModuleRecordCounter` callback (1.2.0) supplying domain record counts for
  mass-deletion protection when the default JSON list heuristic is not sufficient.
- `indexMergedUploadProgress`: whether a merged upload reports module index/total. It defaults
  true; set false for an indeterminate phase.

Callbacks return final strings without package-side reformatting. Applications may
return compact or pretty-printed JSON.

## Merge outcomes

`ModuleMergeOutcome` supports two states:

- Conflict-free: `mergedJson` is required.
- Pending: `conflicts` and `buildResolvedJson` are required; `state` may retain an app-typed merge
  result so a P3 facade can rebuild its existing `PendingSync` fields.

`ModuleConflict` stores opaque local/remote app records, display name, existing record ID, and a
`resolutionKey`. The key defaults to the ID but can be namespaced for modules with multiple record
containers that can reuse IDs.

## `ModuleRegistry`

The registry freezes insertion order and provides lookup maps by `fileName` and `moduleId`. It
rejects empty or duplicate identifiers. Order is behaviorally significant: it controls WebDAV
request order, progress indices, partial-write order, conflict order, image-reference order, and
joined error order.
