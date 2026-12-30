# lib/src/replica/migration.dart

`allowEmpty` 允许用户显式选择全新的本机空库。旧云端导入使用有大小限制的只读请求，禁止重定向。`concurrentMerges` 指定同步领域合并规则，`afterMerge` 可在同一版本读取关联文档。

可选的 `validateImport` 回调能拒绝宽松旧模型可能静默丢弃的字段，在拆分前和重建后分别执行。

`ReplicaMigration` 配合宿主的 `ModuleRegistry` 和 `ReplicaLayout` 使用。每个模块声明集合字段及稳定键列。空列列表表示字典，空模块布局表示单例。`split` 和 `document` 往返保留顺序及未知字段，拒绝重复键与损坏引用。

`importInto` 两次核对静止的数据源，暂存引用的图片并提交到全新候选库。`fromDirectory` 按白名单读取，`fromBackup` 支持旧版内联图片及外部图片备份，`fromLegacyCloud` 只执行明确授权的读取。数据源不可用或发现旧锁时终止。宿主必须排空写入、过滤敏感字段，并在发布前审阅候选库。不会自动扫描云端或删除旧数据。
