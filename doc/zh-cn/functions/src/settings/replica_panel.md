# lib/src/settings/replica_panel.dart

可选的 `pauseForPreview` 在读取来源前等待宿主后台写入结束。关闭或放弃预览时调用释放回调。最终仍会校验来源，防止并发编辑被覆盖。

`ReplicaSetupLabels` 提供本地化的进度、恢复操作和针对性建议。预览失败时 `_run` 保留来源选项。`_refresh` 只重新生成候选库，用户需要再次确认。协调器忙时保留审阅和已有选择。登记竞争或发布中断时重新查询登记状态。错误提示在操作上方单独显示，并拥有独立的无障碍节点。

已审阅的本机来源变化时，向导在刷新期间保持第三步。用户也可返回来源选择，复用原来的服务器检查结果。

预览显示用户指定的目录，内部子目录由传输层管理。`MyAppsReplicaPanel.build` 读取宿主提供的 `ReplicaLabels` 和实时工作区状态。`_open` 展示 `_ReplicaFlow`。其 `createState` 创建 `_ReplicaFlowState`，通过 `labels` 和 `workspace` 访问文案与工作区。成功切换、完成冲突审阅或批准恢复后，宿主收到刷新回调。

`_run` 防止异步操作重复触发。`_check` 获取授权，`_prepare` 创建独立预览，`_show` 保存审阅状态。`build` 展示可滚动界面，`_row` 展示每一项差异。`_apply` 应用用户选择及已核对的版本，`dispose` 释放取消的候选库。

`_failure` 显示当前步骤，以及可用的 WebDAV 请求方法和 HTTP 状态码。宿主可通过 `ReplicaErrorLabels` 提供网络异常、目录或地址错误、临时锁定、限流、服务器故障和配额不足时的处理建议。诊断信息不包含响应正文、地址、凭据或原始异常。
