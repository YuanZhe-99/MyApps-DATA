# lib/src/webdav/sync_journal.dart

位于 `.sync_base/` 下的持久化同步事务日志、不含凭据的端点身份命名空间隔离、持久化冲突摘要、设备本地同步健康状态以及隐私安全的诊断环形日志（1.2.0 新增）。

## 声明

本文件记录了 46 个声明，涵盖：

- 枚举：`SyncErrorCategory`、`SyncHealthState`、`SyncModulePhase`。
- 摘要辅助函数：`sha256Hex`、`sha256BytesHex`。
- 值类型：`SyncEndpointIdentity`、`SyncModuleCheckpoint`、`SyncJournalEntry`、`PersistedPendingConflict`、`PersistedSyncState`、`SyncDiagnosticEvent`。
- 存储器：`SyncJournalStore`（`readJournal`、`writeJournal`、`clearJournal`、`writeStagedPayload`、`readStagedPayload`、`clearStaging`、`readPendingConflicts`、`writePendingConflicts`、`readState`、`writeState`、`updateState`、`readEndpointIdentity`、`ensureEndpointNamespace`、`invalidateAfterLocalReplace`、`appendDiagnostic`、`readDiagnostics`）。

`updateState` 在同一 isolate 的不同存储实例之间串行执行读取和替换。调度器只更新自己的字段。
若引擎请求开始后又发生本机编辑，`writeState` 会保留较新的代次计数。

## 磁盘布局（`.sync_base/`）

所有文件仅保留在设备本地 `.sync_base/` 下，绝不上传至 WebDAV，绝不进入备份或 ZIP 导出，并由 `migrateStorageContents` 自动迁移（不变量 I2）：

- `sync_journal.json`：活跃事务检查点（`planned`、`localStaged`、`uploading`、`uncertainWrite`、`remoteCommitted`、`committed`、`conflict`、`failed`）及延迟释锁标记；干净完成后自动清除。
- `staging/<fileName>.staged`：提交前暂存的合并结果；干净完成后清除。
- `pending_conflicts.json`：跨重启保留的未解决冲突 ID 与快照摘要。
- `sync_state.json`：持久化的脏/完成代数、各阶段同步时间、健康状态和待补传图片队列。
- `endpoint_identity.json` 与 `endpoints/<fingerprint>/`：活跃端点指纹（由规范化服务器地址、用户名与远端路径计算，绝不包含密码）及切换服务器/账户/目录时归档的基线快照。升级自 1.2.0 之前版本时无缝接管原有基线。
- `sync_diag.jsonl`：容量受限（默认 200 行）的脱敏 UTC 诊断事件日志，不含任何凭据、URL、API 密钥或用户数据正文。
