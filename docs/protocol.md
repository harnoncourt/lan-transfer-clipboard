# 协议规范

本文档描述 0.2.0 的局域网发现协议和传输协议。版本号为 `2`，收发双方都需要升级。

## 端口

| 用途 | 协议 | 端口 |
| --- | --- | --- |
| 设备发现 | UDP broadcast | `45671` |
| 内容传输 | HTTP | 启动时随机可用端口 |

HTTP 端口会通过 UDP `hello` 消息告知其他设备。

## 设备发现

每台设备启动后绑定 UDP `45671`，并每 3 秒广播一次 `hello`。当前实现会同时发送到：

- `255.255.255.255:45671`：limited broadcast（iOS 除外，系统会拒绝该地址）。
- 本机 IPv4 地址推导出的 directed broadcast。iOS 使用系统提供的子网掩码，例如 `10.0.12.0/23` 会发送到 `10.0.13.255:45671`；其他平台目前按 `/24` 推导。

这样可以覆盖一部分不可靠转发 limited broadcast、但允许网段定向广播的局域网环境。iOS 端只使用由实际掩码计算出的 directed broadcast。协议层仍然只定义 `hello` payload，广播目标属于当前客户端实现策略。

### Hello Payload

```json
{
  "type": "hello",
  "deviceId": "stable-device-id",
  "deviceName": "MacBook-Pro",
  "platform": "macos",
  "port": 51432,
  "version": 2
}
```

字段说明：

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `type` | string | 是 | 当前固定为 `hello` |
| `deviceId` | string | 是 | 本机稳定设备 ID |
| `deviceName` | string | 否 | 显示给用户的设备名称 |
| `platform` | string | 否 | `macos`、`windows`、`android`、`ios` 等 |
| `port` | number | 是 | 本机 HTTP server 端口 |
| `version` | number | 是 | 协议版本 |

### 在线状态

设备收到远端 `hello` 后更新本地 peer 列表。超过 15 秒没有收到某个设备的心跳，则认为该设备离线。

Android 端会在原生层申请 `WifiManager.MulticastLock`，用于提升 UDP 广播/组播接收可靠性。这不是协议字段，只是 Android 平台实现细节。

首次启动时，如果 UDP 绑定失败，接收端会释放刚打开的 HTTP 端口。运行中发现服务异常关闭时，已有 HTTP 传输不受影响。前台每 3 秒重试，返回前台时立即重试；界面将发现失败与没有在线设备区分显示。

### 自身过滤

如果收到的 `deviceId` 等于本机 `deviceId`，忽略该消息。

## HTTP 传输协议

每台设备启动一个 HTTP server，绑定 `0.0.0.0` 和随机可用端口。

接收端最多同时处理 4 个请求，满载时返回 `503`，发送方可稍后重试。文件和剪贴板只有在接收记录已写入磁盘后才返回 `204`。如果文件已保存但记录写入失败，接收端保留文件并返回 `500`；重发可能产生同名副本。

### `GET /info`

返回本机设备信息，格式与 `hello` payload 基本一致。

响应示例：

```json
{
  "type": "hello",
  "deviceId": "stable-device-id",
  "deviceName": "MacBook-Pro",
  "platform": "macos",
  "port": 51432,
  "version": 2
}
```

### 先申请，再传输

文件使用 `POST /offer/file`，文本使用 `POST /offer/clipboard`。申请只发请求头，不发送正文：

```http
Content-Length: 0
X-Transfer-Size: 12345
X-Device-Name: My%20Mac
X-File-Name: report.pdf
```

设备名和文件名用 URI 组件编码，仅文件申请携带文件名。大小为后续正文的精确字节数。接收端显示实际来源 IP 和未经验证的设备名，60 秒未同意则拒绝。最多 4 笔传输、同一来源 IP 最多 2 笔，包含待确认和已预留的传输。

同意后返回 `204` 和 `X-Transfer-Token` 响应头。30 秒内开始向同一接收端上传，正文请求必须携带该一次性凭据和精确的 `Content-Length`，来源 IP 与类型必须一致，文件名沿用申请值。申请获批不等于传输完成。凭据不提供身份认证或加密。

单文件上限 2 GiB。申请和上传开始时都要核对磁盘空间，计入所有在途文件及 512 MiB 余量；Android 按双份文件计算。实际读取长度不符不发布文件。

### `POST /clipboard`

发送剪贴板文本。

请求头：

```http
Content-Type: application/json
Content-Length: 31
X-Transfer-Token: <token>
```

请求体：

```json
{"text":"hello from clipboard"}
```

成功响应：

```http
204 No Content
```

`text` 必须是非空白字符串，JSON 格式或字段不合法时返回 `400`，不会生成收件记录。上限为整个 UTF-8 JSON 请求体 1 MiB。发送前检查大小，超限申请返回：

```http
413 Request Entity Too Large
```

### `POST /file`

发送文件二进制内容。

请求头：

```http
Content-Type: application/octet-stream
X-Transfer-Token: <token>
Content-Length: 12345
```

请求体为原始文件字节。

成功响应：

```http
204 No Content
```

接收端会：

1. 读取申请中的 `X-File-Name`。
2. URL decode 文件名。
3. 替换文件名中的非法路径字符；`.`、`..` 或清理后为空的名称回退为 `received-file`。
4. 保存到平台接收目录。Android 使用系统下载目录 `Download/LAN Transfer`；桌面端使用应用文档目录。
5. 如果目标目录中已有同名文件，自动追加 `(1)`、`(2)` 等后缀，避免覆盖旧文件。
6. 写入接收记录，标题使用实际保存后的文件名。

如果上传中途断开，接收端清理临时文件，不写入接收记录。连续 60 秒未收到文件数据（剪贴板为 15 秒）即中止该请求；发送方可能收到 `408` 或观察到连接关闭。

## 错误处理

- 拒绝或没有有效授权返回 `403`，确认超时返回 `408`。
- 长度或类型不匹配返回 `400`，超限申请返回 `413`，文件空间不足或无法检查返回 `507`。

- 未知路径返回 `404`。
- 剪贴板请求格式不正确返回 `400`，请求体超过 1 MiB 返回 `413`。
- 未捕获异常返回 `500`，且不会影响服务端处理后续请求。
- 发送端收到 `>= 300` 的 HTTP 状态码时抛出错误。
- 发送端连接远端超时为 10 秒。
- 剪贴板发送响应超时为 15 秒。
- 文件发送上传/响应超时为基础 60 秒，并按文件大小放宽：按至少 1 MB/s 的速率估算，每 MB 追加 1 秒，避免大文件被固定超时切断。

后续建议引入统一错误结构：

```json
{
  "error": {
    "code": "file_too_large",
    "message": "File exceeds the receiver limit."
  }
}
```

## 兼容性策略

旧版仍可能出现在发现列表，但不支持确认流程。新版不接受无授权的上传，也不回退到旧协议。后续新增字段时保持向后兼容：

- 接收方忽略未知字段。
- 必填字段不随意改名。
- 破坏性变化提升 `version`。

## 生产化协议建议

生产版本应加入：

- 配对握手。
- 设备公钥。
- 消息签名。
- 端到端加密。
- 文件 hash 校验。
- 分片上传。
- 断点续传。
- 传输进度事件。
