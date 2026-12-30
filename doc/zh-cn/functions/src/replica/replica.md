# lib/src/replica/replica.dart

`ReplicaWorkspace` 管理应用的活动绑定。关联模块使用 `transaction` 一并提交，调度器订阅 `localChanges`，合并连续保存触发的同步。

`Replica.open` 在独立 isolate 中启动本机 SQLite 写入器。为每个绑定指定稳定的 `appId` 和独立本地目录。不要把活动库放在网络挂载上或复制打开中的 WAL 数据库。同步或恢复完成后调用 `close` 排空命令并关闭连接。

`ReplicaKey` 由模块和 ID 组成。`ReplicaValue` 是完整的 JSON 对象。`ReplicaChanges` 中的空值表示删除。`read`、`snapshot` 和 `status` 返回独立副本。`commit` 可传入审阅时的 `expectedRevision` 防止过期覆盖，一次调用可以跨模块提交关联修改。`conflicts` 显示共同基线、本机和远端候选。`resolve` 要求提供审阅版本。

`stageImage` 校验不可变内容。把返回值以 `Replica.imageKey(name)` 为键，与相关业务记录一起提交。`readImage` 检查长度和摘要。`_checkName`、`_encode` 和 `_decode` 约束输入。`_serve`、`_run`、`_guard` 和 `_edit` 串行处理命令，仅在提交后通知本地修改。
