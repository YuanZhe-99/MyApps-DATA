# lib/src/replica/sync.dart

`sync(createOnly: true)` 在其他设备已登记资料库时报告 `ReplicaSetupIssue.remoteChanged`。向导重新检查登记并进入加入流程，保留先登记的根文件。

`discover` 只读取登记信息。`createOnly` 在其他设备抢先登记时中止，`expectedDataset` 检查资料库身份，`pullOnly` 暂存远端快照且不发送本机差异。受管接收流程先校验新远端基线，再更新记录。

`_round` 上传对象后调用 `beforeReplace`，避免 Nextcloud 在同一秒内替换 `CURRENT.json` 时重复使用 ETag。等待期间保留原验证器，其他设备抢先写入时仍须重新核对，重复的验证器不能确认写入成功。

`ReplicaSync` 要求有效的授权回调。`probe` 检查当前应用目录。`sync()` 加入或更新已登记的库，仅 `sync(initialize: true)` 可登记已审阅的候选库。`scheduler` 创建尚未启动的生命周期调度器，保存后防抖，自动尝试至少间隔一分钟，不自动建库。

`_session`、`_prepare` 和 `_register` 隔离应用路径、检查前置条件、上传并验证完整候选库，最后排他创建 `v2/ROOT.json`。`_identity`、`_descriptor` 和 `_segments` 校验版本元数据。`_round` 和 `_upload` 先传对象，再使用强条件替换 `CURRENT.json`。每份清单保留各写入端的最近回执。索引累计 32 段后合并为检查点。

`_Publication.cursor`、`freeze` 和 `accept` 在中断前后保留 `_Cursor` 和 `_Batch`。`_ReplicaTransport` 将 `_cursor`、`_freeze`、`_accept`、`_blob` 和 `_inflate` 交给后台处理。加入时保留仅本机存在的差异供审阅。尚有冲突时暂缓整个出站批次，直至裁决。具体领域合并和逐项删除确认由上层负责。
