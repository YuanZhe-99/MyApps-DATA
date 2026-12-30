# lib/src/replica/setup.dart

`ReplicaActivation.inspect` 在确认授权后检查登记。`prepare` 准备选定的 `ReplicaSource`，返回需要释放的 `ReplicaSetup`。`_open` 和 `_prepare` 隔离本机、旧版云端和已登记资料库。`_compare` 将每项差异列入 `ReplicaReview`。加入时默认采用云端快照，仅显式勾选的本机修改会进入待发队列。

`activate` 校验 `_unchanged`、远端版本、旧版未决冲突和发布前置条件。所有对象校验成功后才登记。其他设备先登记时需要重新加入。`dispose` 只释放此次预览。`review` 和 `resolveReview` 检查修订号，防止旧选择覆盖新数据。
