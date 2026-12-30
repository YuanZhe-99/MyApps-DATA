# MyApps-DATA (`myapps_data`)

Shared WebDAV sync & data-management (backup/restore, ZIP import/export) Flutter package.
Applications integrate it through module descriptors and storage adapters, retaining
their own models, data, UI and domain policies. Document concrete integrations in
the corresponding application repository.

The [record engine](doc/en-us/functions/src/replica/replica.md) supports opt-in local SQLite
transactions, independent incremental archives and conditional WebDAV publication below the
configured application root. The [file-backed timeline](doc/en-us/functions/src/replica/module_timeline.md)
can be enabled independently while existing file synchronization remains active.

Use [ReplicaWorkspace](doc/en-us/functions/src/replica/workspace.md) to bind an
application's modules, backups and ZIP transfers to SQLite. The
[setup panel](doc/en-us/functions/src/settings/replica_panel.md) checks a server,
previews a candidate and switches only after confirmation. The original root
files and old cloud data remain separate from the new library.

The package provides shared sync-progress and wake-lock helpers, JSON preservation, generic record
merging, atomic file replacement with optional serialized write queues, the WebDAV transport client
and generic sync engine (ordered app modules, upload-lock lifecycle, base snapshots, conflict
finalization, image sync, and force operations), the local backup engine (v2 blob store,
reference-counted GC, retention, guarded daily auto-backup, and validate-before-write v1/v2 restore
with the auto-sync-disable safety rule), the ZIP transfer engine (registry-driven export allowlist,
traversal-safe two-phase import, per-app strictness knobs), and the auto-sync scheduler
(lifecycle/debounce/periodic core with app hooks preserving each app's trigger topology and side
effects). Package-owned request and format goldens cover synthetic single-module
and multi-module registries in CI.

- Documentation: [`doc/en-us/`](doc/en-us/) — start at its README.
- Behavior contract (invariants, accepted unifications): [`doc/en-us/invariants.md`](doc/en-us/invariants.md).
- Shared behavior and configuration: [`doc/en-us/feature-matrix.md`](doc/en-us/feature-matrix.md).
- Contributor and agent rules: [AGENTS.md](AGENTS.md).

## Consuming (apps)

Embedded as a git submodule + pub path dependency:

```bash
# once per app repo
git submodule add ../MyApps-DATA.git packages/myapps_data
```

```yaml
# app pubspec.yaml
dependencies:
  myapps_data:
    path: packages/myapps_data
```

Fresh app clone: `git clone --recurse-submodules <app-url>` (or `git submodule update --init`).

Bump an app to a newer shared version:

```bash
cd packages/myapps_data
git fetch origin --tags && git checkout vX.Y.Z
cd ../.. && flutter analyze && flutter test
git add packages/myapps_data && git commit -m "Bump myapps_data to vX.Y.Z"
```

## Contributing back

The submodule checks out detached; switch to a branch first (`git switch main`).
Push to **both** remotes (`origin`, `github`) before committing any app's pointer bump.

## Verify

```bash
flutter pub get && flutter analyze && flutter test
```

The P2.10 fixtures verify by default with `flutter test
test/golden/shared_engines_golden_test.dart`. Re-record an intentional change
with `flutter test --dart-define=GOLDEN_RECORD=true
test/golden/shared_engines_golden_test.dart`.
