# lib/src/settings/webdav_settings.dart

Pass `replica` to `webDavStatusOf` to read pending, publication and conflict state directly from SQLite. Set `allowForce` to false after activation. Use [the setup panel](replica_panel.md) for activation and review.

## Declarations

| Declaration | Responsibility |
|---|---|
| `MyAppsWebDavSettings` constructor/build | Four connection fields, obscured password, endpoint-change callback and optional endpoint content |
| `MyAppsWebDavConnectionActions` constructor/build | Save and test actions with external busy state |
| `MyAppsWebDavSyncActions` constructor/build | Manual sync and force actions with external busy state |
| `MyAppsWebDavAutoSync` constructor/build | Automatic-sync preference |
| `MyAppsWebDavDisconnect` constructor/build | Disconnect affordance |
| `WebDavStatusSnapshot`, `webDavStatusOf` | Expose pending work, failures, uncertainty, conflict state, warning counts and timestamps without raw diagnostics |
| `MyAppsWebDavStatus` constructor/build | Present actionable states alongside the time of the last successful sync |
| `_pairedActions` | Stack long controls when the available width or text scale requires it |

Applications
own controllers and their disposal, labels, default remote paths, credentials,
confirmation dialogs, conflict resolution, progress text and persistence. The
widgets perform no network or storage operations; actions only call supplied
callbacks. Optional endpoint content supports domain-specific security information.
