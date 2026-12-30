# lib/src/replica/transport.dart

`_endpoint` 根据规范化根目录和账号生成绑定标识。`request(legacyRead: true)` 只允许 GET 单个合法文件名或图片目录的直接子文件。日常请求始终在 `v2/` 下。

`_applicationRoot` 保留显式空路径和自定义路径。`_Dav.endpoint` 按账户及实际目录隔离状态。`request` 关闭重定向，限制耗时及字节数，返回 `_Response` 或分类的 `ReplicaHttpException`。`_strong` 拒绝缺失或弱验证器。

`mkdir`、`put`、`probe` 和 `object` 实现初始化、排他创建、条件替换和二进制传输校验。探测失败时禁止发布。探测无法保证服务器持久性，启用前需在目标部署验证并发写入及中断。`tool/replica_probe_test.dart` 通过 `REPLICA_DAV_PORT` 接收临时本机环回服务端口。
