# lib/src/replica/setup.dart

`_checkLegacy` 在暂存前及持有切换锁时分别检查旧版未决冲突和结果不明的上传。`ReplicaSetupException` 携带 `ReplicaSetupIssue` 及可选的注册模块标识。本机预览过期后须重新生成并由用户确认。协调器忙时可保留预览。`ReplicaSetup.phase` 标明最后到达的步骤，包括云端发布和本机安装。开始发布后，必须重新查询登记状态才能提供新候选库。

`ReplicaActivation.inspect` 在确认授权后检查登记。`prepare` 准备选定的 `ReplicaSource`，返回需要释放的 `ReplicaSetup`。`_open` 和 `_prepare` 隔离本机、旧版云端和已登记资料库。`_compare` 将每项差异列入 `ReplicaReview`。加入时默认采用云端快照，仅显式勾选的本机修改会进入待发队列。

`_inlineCount` 将键重复的列表中的每一项计入预览。刷新本机预览时，同一账号和目录可在五分钟内复用成功的服务器能力检查。发布前仍会重新核对登记。本机复核比较规范化的模块摘要和原图片摘要，工作进程无需再运行宿主校验器。

`activate` 校验 `_unchanged`、远端版本、旧版未决冲突和发布前置条件。所有对象校验成功后才登记。其他设备先登记时需要重新加入。`dispose` 只释放此次预览。`review` 和 `resolveReview` 检查修订号，防止旧选择覆盖新数据。
