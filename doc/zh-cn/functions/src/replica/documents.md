# lib/src/replica/documents.dart

`_DocumentCommands` 将 `_document`、`_reviewRows` 和 `_projectSince` 发送给 SQLite 后台线程，不捕获网络会话。`ReplicaExport` 仅包含允许导出的业务文档及引用图片。

`_Documents.document` 重建单个注册模块。`saveDocuments` 比较规范化的键和值，将修改和待发状态一起提交。`exportDocuments` 读取一致视图。`archiveDocuments` 创建独立检查点或增量，并通过 `_expire` 在合并到期节点后维护归档游标。`projectImages` 从校验过的对象重建可丢弃的图片缓存。

`verifyIncoming` 独立于本机改动校验服务器基线。`mergeConcurrent` 调用显式登记的同步领域规则，`normalizeMerged` 在同一事务内执行跨模块转换。`_compatibleOrder` 区分独立新增与重排，`_repairOrder` 从实际选择的记录推导集合成员。`reconcileDocuments` 和 `applyReview` 接受新视图前均调用 `validateDocuments`。未决冲突持久保存，并暂停发布。
