# lib/src/settings/replica_panel.dart

`MyAppsReplicaPanel.build` 读取宿主提供的 `ReplicaLabels` 和实时工作区状态。`_open` 展示 `_ReplicaFlow`。其 `createState` 创建 `_ReplicaFlowState`，通过 `labels` 和 `workspace` 访问文案与工作区。成功切换、完成冲突审阅或批准恢复后，宿主收到刷新回调。

`_run` 防止异步操作重复触发。`_check` 获取授权，`_prepare` 创建独立预览，`_show` 保存审阅状态。`build` 展示可滚动界面，`_row` 展示每一项差异。`_apply` 应用用户选择及已核对的版本，`dispose` 释放取消的候选库。

`_failure` 显示当前步骤，以及可用的 WebDAV 请求方法和 HTTP 状态码。宿主可通过 `ReplicaErrorLabels` 提供网络异常、目录或地址错误、临时锁定、限流、服务器故障和配额不足时的处理建议。诊断信息不包含响应正文、地址、凭据或原始异常。
