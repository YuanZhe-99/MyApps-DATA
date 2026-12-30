# lib/src/backup/backup_engine.dart

手动备份、每日备份与还原前的保护点共用一份本机时间线。首份备份是检查点，后续保存变更记录、显式删除及共享图片引用。已有独立备份包仍可用于还原。

`BackupEngine` 使用传入的 [ModuleTimeline](../replica/module_timeline.md) 或工作区的编解码器。未提供布局时，每个注册的 JSON 文档作为一条头记录保存。启用 SQLite 后直接读取修订。`loadSettings` 忽略 `incrementalBackupEnabled`，`saveSettings` 移除该键，保留无关偏好。

## 声明

| 声明 | 种类 | Tier | 用途 |
|---|---|---|---|
| `BackupClock` | 类型别名 | A | 提供当前本地时间；可为测试注入。 |
| `RestoreResult` | 类 | A | 报告恢复成功、写入标志和缺失图像数。 |
| `RestoreResult` | 构造函数 | A | 创建一个不可变的恢复结果。 |
| `BackupInfo` | 类 | A | 描述一个被列出的备份捆绑。 |
| `BackupInfo` | 构造函数 | A | 创建一个不可变的备份信息条目。 |
| `BackupInfo.displaySize` | getter | A | 以与应用相同的方式格式化 B/KB/MB。 |
| `BackupEngine` | 类 | A | 创建/列出/恢复/删除备份，外加每日自动备份。 |
| `BackupEngine` | 构造函数 | A | 绑定存储、注册表和 J 开关。 |
| `BackupEngine.loadSettings` | 方法 | A | 从配置读取 `autoBackupEnabled`/`backupRetentionDays`。 |
| `BackupEngine.saveSettings` | 方法 | A | 持久化这两个键，保留无关的配置键。 |
| `BackupEngine._getBackupDir` | 私有方法 | A | 解析/创建 `backups/`。 |
| `BackupEngine._getBlobDir` | 私有方法 | A | 解析已有备份的图片目录，不创建目录。 |
| `BackupEngine._parseStamp` | 私有静态方法 | A | 严格解析文件名时间戳。 |
| `BackupEngine.createBackup` | 方法 | A | 创建或复用恢复点，执行到期清理。 |
| `BackupEngine.runAutoBackupIfNeeded` | 方法 | A | 受守卫的每日一次自动备份。 |
| `BackupEngine.listBackups` | 方法 | A | 最新优先列出，带损坏标志和 blob 大小。 |
| `BackupEngine.getBackupModules` | 方法 | A | 报告一个捆绑中的模块 id。 |
| `BackupEngine._safeImageBasename` | 私有静态方法 | A | 宽容的平铺图像键净化（J17）。 |
| `BackupEngine._loadWebDavConfig` | 私有方法 | A | 为 I5 交互加载 `webdav_config.json`。 |
| `BackupEngine._saveWebDavConfig` | 私有方法 | A | 原子地持久化 `webdav_config.json`。 |
| `BackupEngine._enableAutoSyncAfterUntouchedRestore` | 私有方法 | A | 尽力而为地重新启用自动同步。 |
| `BackupEngine.restoreBackup` | 方法 | A | 先校验后写入的恢复，带 I5 自动同步开关。 |
| `BackupEngine.deleteBackup` | 方法 | A | 合并受影响的备份链或删除已有独立备份包。 |
| `BackupEngine._cleanOldBackups` | 私有方法 | A | 按龄保留（0 = 永久），通过轻量的时间戳/mtime 列表实现。 |
| `BackupEngine._collectUnreferencedBlobs` | 私有方法 | A | 保守的引用计数 blob GC。 |

## 归档格式

新清单写入 `backups/timeline-v3/`，采用格式 3，以内容的 SHA-256 摘要命名。已有 `backup_*.json` 的 `BackupInfo.changedRecords` 为空，可通过 `_imageRefs` 引用图片或在 `_images` 中内嵌 base64。

## 保留

删除或过期的节点会并入下一保留节点。若没有保留的祖先，后继成为检查点，否则只保存相对最近保留祖先的差异。验证、发布和 SQLite 游标更新共用归档锁，只回收所有保留节点均不再使用的对象。

即使内容未变化而复用早期恢复点，也始终保留当前点。保留期大于零时，`_cleanOldBackups` 同时按文件名日期或修改时间清理过期的独立备份包。

## Blob 存储与 GC

删除独立备份包后，`backups/blobs/` 中仍被引用或处于 `blobGcGrace` 宽限期内的图片会保留。无法解析引用时停止回收。时间线使用独立的图片目录。

## 恢复

`restoreBackup` 在首次写入前通过 `DataModule.validate` 校验每个被选模块的负载（K8），用 P2.4 辅助原子写入，并从 v2 blob 引用或旧 v1 内联 base64 恢复图像。缺失 blob 增加 `missingImages` 但不使恢复失败。图像键用宽容的 `_safeImageBasename`（J17）净化：接受裸基名和 `images/<name>` 键；拒绝路径穿越、嵌套和绝对路径。

启用 `syntheticImagesModule`（J3）时，`getBackupModules` 在一个捆绑携带任一种图像格式的情况下追加 `images` 模块 id，并且图像恢复以该模块被选中为前提。否则图像总是恢复。

## I5 自动同步交互

当 `webdav_config.json` 存在、已配置且 `autoSync: true` 时，`restoreBackup` 在首次文件写入**之前**禁用自动同步。如果随后恢复以 `wroteAnything == false` 失败（本地数据可证明未被触碰），则尽力而为地重新启用自动同步；在其它所有结果下它保持关闭。恢复后的资料库需明确批准后才能同步。

## 自动备份

`runAutoBackupIfNeeded` 检查每日偏好和可读的时间线清单，合并重叠检查，并在保存失败后允许重试。宿主负责触发时机。

## 1.2.0 同步协调

`restoreBackup` 通过 `SyncOperationCoordinator.forDirectory(appDir).runExclusiveAfterDraining` 执行，在禁用自动同步或替换本地文件之前取消并排空任何正在进行的自动同步；写入文件后经由 `SyncJournalStore.invalidateAfterLocalReplace` 使陈旧同步日志与待定冲突失效。
