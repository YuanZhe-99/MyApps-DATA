# lib/src/replica/ledger.dart

受管数据库在打开时绑定应用编解码器。`edit` 通过 `review` 同时处理冲突和集合索引。校验失败或版本过期时，游标与本机数据都不会改变。

`_Ledger.open` 检查应用身份和模式版本，获取写锁并启用 WAL、FULL 与外键。`transaction` 在同步执行的一组写入失败时回滚。`close` 释放连接和锁。

`edit` 更新当前值，`record` 追加修订和变更后内容。待发索引由当前值与最近观测到的远端值比较生成。`row`、`revision`、`status`、`snapshot`、`conflicts`、`get` 和 `set` 服务于后台命令。`_Rows` 和 `_key` 按带模块的身份索引规范化记录。

`stageImage` 和 `image` 与归档共用 `_publish` 和 `_verified`。保留未公布的对象与历史，宿主启用前需要考虑存储容量。
