# lib/src/replica/timeline.dart

单次持锁合并期间，`_replay` 可按图片摘要复用已验证的字节数。预览和还原时仍会独立读取并校验图片。

`ReplicaTimeline.archive` 发布独立的格式 3 `RecoveryPoint` 清单。首段为检查点，后续段保存已修改记录与明确删除标记。累计 64 段后从新检查点开始。未变化的版本可单独命名。`list` 读取清单，`preview` 验证整条依赖链与图片。

`restore` 复核审阅版本，调用宿主持久化的 `disableAutoSync`，保护恢复前状态，再将选定键或整份恢复点写成新编辑。请包含依赖键。恢复后审阅结果再调用 `approveRestore`。此操作不会重新开启宿主的调度器。

`_archive`、`_manifest` 和 `_replay` 管理独立文件。`_pack` 和 `_unpack` 校验版本链，压缩前后分别限制 64 MiB。`_LimitedBytes.add` 在 `close` 前限制解压大小。
