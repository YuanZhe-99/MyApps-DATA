# lib/src/settings/webdav_settings.dart

给 `webDavStatusOf` 传入 `replica` 后，待发、发布中和冲突状态均来自 SQLite。启用后将 `allowForce` 设为 false。通过[设置面板](replica_panel.md)完成启用及审阅。

## 声明

| 声明 | 职责 |
|---|---|
| `MyAppsWebDavSettings` constructor/build | 四个连接字段、隐藏密码、端点变更回调和可选端点内容 |
| `MyAppsWebDavConnectionActions` constructor/build | 保存和测试操作，执行中状态来自外部 |
| `MyAppsWebDavSyncActions` constructor/build | 手动同步和强制操作，执行中状态来自外部 |
| `MyAppsWebDavAutoSync` constructor/build | 自动同步偏好 |
| `MyAppsWebDavDisconnect` constructor/build | 断开连接入口 |
| `WebDavStatusSnapshot`、`webDavStatusOf` | 提供待同步、失败、未确认写入、冲突、警告数量及时间，不包含原始诊断文本 |
| `MyAppsWebDavStatus` constructor/build | 展示需要处理的状态和最近成功同步时间 |
| `_pairedActions` | 根据实际宽度和文字缩放决定是否纵向排列按钮 |

应用负责控制器及其释放、文案、
默认远程路径、凭据、确认对话框、冲突解决、进度文案和持久化。组件不执行网络或
存储操作，操作只调用提供的回调。可选端点内容支持领域专用安全信息。
