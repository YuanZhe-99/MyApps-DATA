# lib/src/settings/backup_timeline.dart

`MyAppsBackupTimeline` 接收按时间倒序排列的元数据、应用本地化文案、设置组件和原有创建、恢复、删除回调。构造函数及 `createState` 保留应用的设置边界。

`_BackupTimelineState.build` 按本地日期分组，显示最新可读恢复点，所有备份按时间排列，省略格式标签及筛选。`BackupInfo.beforeRestore` 标识恢复前保护点。损坏条目允许删除，禁止恢复。`_perform` 防止重复操作，并在对话框关闭或操作失败后恢复控件。
