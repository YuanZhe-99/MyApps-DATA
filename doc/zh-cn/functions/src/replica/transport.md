# lib/src/replica/transport.dart

`_endpoint` 根据规范化根目录和账号生成绑定标识。`request(legacyRead: true)` 只允许 GET 单个合法文件名或图片目录的直接子文件。日常请求始终在 `v2/` 下。

`_applicationRoot` 保留显式空路径和自定义路径。`_Dav.endpoint` 按账户及实际目录隔离状态。`request` 关闭重定向，限制耗时及字节数，返回 `_Response` 或分类的 `ReplicaHttpException`。`_strong` 拒绝缺失或弱验证器。

`mkdir` 先尝试创建指定目录。收到 HTTP 409 后，可在 `remotePath` 范围内补建缺少的父目录，止于服务器地址。`put` 执行一次条件写入。`object` 校验二进制传输。

Nextcloud 在一秒内多次写入时可能沿用同一个 ETag，即使文件大小已经变化。`beforeReplace` 用单调时钟记录读取响应（含 HTTP 304）后的时长，确保条件替换与上次文件修改至少相隔一秒。上传对象的时间计入间隔，不增加请求，空闲检查无需等待。仍必须使用原始 If-Match 条件。

`probe` 等待对同一临时文件的两次并发写入都结束。Nextcloud 可能对其中一次或两次写入返回 HTTP 423。若两次都被锁定，探测会短暂等待，按原条件单独重试其中一次。并发创建失败的一方也可能收到 HTTP 404，此时仅在另一方确认创建成功后继续验证。每个阶段都必须恰好写入成功一次，另行验证重复创建或过期替换返回 HTTP 412，并读回匹配的内容和强 ETag。替换后标签必须变化。持续锁定或两次都成功会中止设置。即使另一请求失败，也会清理已确认创建的临时文件。业务数据写入不使用此重试。探测无法保证服务器持久性。`tool/replica_probe_test.dart` 通过 `REPLICA_DAV_PORT` 接收临时本机环回服务端口。
