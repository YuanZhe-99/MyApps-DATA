# lib/src/settings/backup_timeline.dart

`MyAppsBackupTimeline` accepts newest-first metadata, application-localized labels, a settings widget and the existing create, restore and delete callbacks. Its constructor and `createState` retain the application's settings boundaries.

`_BackupTimelineState.build` groups local timestamps by date, shows the latest readable point and offers full and incremental filters when both exist. A restore protection point is distinguished by `BackupInfo.beforeRestore`. Corrupt entries can be deleted but cannot be restored. `_perform` prevents overlapping actions and restores controls when a dialog closes or an operation fails.
