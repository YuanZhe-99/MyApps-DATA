# lib/src/replica/module_timeline.dart

`capture(beforeRestore: true)` 在清单中标识新建的保护点。`list` 检查缺失的数据段，并为每个恢复点返回 `beforeRestore`。复用未变化的恢复点时保留原始标签。

`ModuleTimeline` 支持以文件为主存储的应用在 `backups/timeline-v3/` 创建格式 3 恢复点。`capture` 在 isolate 中执行 `_capture`，将注册模块拆成记录，与最新有效恢复点比较，仅写入压缩后的检查点或增量和引用的图片。发布前会重新读取源文件以检查并发编辑。数据未变化时复用上一恢复点。此适配器在创建备份时仍需读取全部源数据。

`list` 和 `_entries` 提供 `ModulePoint` 元数据。显示大小包含清单和最后一个数据段，不包括共享图片。`_root`、`owns` 和 `blob` 约束归档路径。`bundle` 校验依赖链和图片后在内存中重建模块文件。`delete` 和 `_remove` 保留其他清单仍需的所有对象。`_locked` 排除写入竞争。发现损坏的恢复点会停止自动回收。
