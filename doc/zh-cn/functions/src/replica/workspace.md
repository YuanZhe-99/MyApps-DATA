# lib/src/replica/workspace.dart

每个应用用应用标识、模块编解码器和 `StorageAdapter` 创建一个 `ReplicaWorkspace`。`_active`、`protocolDirectory`、`_current`、`_open` 和 `_bindCodec` 区分未启用设备和已校验绑定的 SQLite 库。`enabled` 与 `needsRecovery` 均在本机检查，只有未处理冲突或上传结果不明时才需要手动恢复。`getAppDir` 隔离同步日志，`readConfig` 和 `writeConfig` 仍把普通偏好设置交给应用。

`read` 和 `write` 用注册文件名定位模块。`transaction` 把关联修改暂存到 `_DocumentBatch`，再由 `_exclusive` 和 `_save` 在预期版本提交。异常时丢弃整批修改。宿主模型仍需要序列化当前编辑的整个模块，未变化的记录不会产生新历史或上传流量。`assets` 和 `profileDirectory` 为显示和编辑提供派生文件。

调度器订阅 `localChanges`，每次刷新消费一次 `consumeChanged`。`accepts` 核对账号与规范化端点，`synchronize` 使用绑定的资料库，遵守 `cancel`、冲突审阅和恢复暂停。`export`、`archive` 和 `replace` 服务于备份及 ZIP 传输。`approveRestore` 只解除已经审阅的暂停。`close` 排空事务并释放后台连接。
