# lib/src/webdav/sync_coordinator.dart

按目录隔离的同步操作协调器、协作式取消令牌、配置代数追踪、单文件写串行化以及尽力而为的操作系统级进程文件锁（1.2.0 新增）。

## 声明

本文件记录了 28 个声明，涵盖：

- `SyncOperationKind`（枚举）：`sync`、`finalize`、`forceUpload`、`forceDownload`、`backupRestore`、`zipImport`、`storageMigration`、`secretExchange`。
- `SyncCancelledException`：带可选 `reason` 的取消异常。
- `SyncCancellationToken`：协作式取消信号，包含 `isCancelled`、`reason`、`whenCancelled`、`cancel`、`throwIfCancelled`、`addListener`、`removeListener`。
- `SyncProcessLock`：基于 `.sync_base/process.lock` 的非阻塞操作系统建议锁（`tryAcquire`、`release`）。
- `SyncOperationCoordinator`：按规范化目录路径键控的进程级协调器（`forDirectory`、`resetForTesting`），暴露 `isBusy`、`activeKind`、`configGeneration`、`bumpConfigGeneration`、`cancelActive`、`tryRunExclusive`、`runExclusiveAfterDraining`、`runModuleWrite`、`moduleGeneration`、`recordLocalWrite`。

## 行为

- 按规范化 `appDir.absolute.path`（Windows 上忽略大小写）键控，使共享同一数据目录的 `WebDavSyncEngine`、`BackupEngine` 和 `ZipTransfer` 自动互斥，无需改动任何应用门面构造函数签名（不变量 I7）。
- `tryRunExclusive` 立即拒绝重叠的同步/冲突提交/强制操作，并可选持有跨桌面进程的 `.sync_base/process.lock`。
- `runExclusiveAfterDraining` 取消活跃同步、在 `drainTimeout` 预算内等待其排空、递增 `configGeneration`，然后安全执行本地替换（`restoreBackup`、`importZip`）。
- `runModuleWrite` 使用 `AtomicWriteQueue` 按文件名串行化读-校验-写提交，防止本地并发保存与同步提交交错覆盖。
