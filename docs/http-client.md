# 调用外部 HTTP 服务

Nova 提供带超时、重试、认证与连接复用的出站 HTTP 客户端。它用于调用第三方 API、内部微服务，或在 Agent 工具中发起 Web 请求。

先从最简单的调用开始，再逐步加上超时、重试与连接复用。

## 最短示例

```mojo
from nova.http.client import request, ClientConfig, Method

def main() raises:
    var cfg = ClientConfig("https://api.example.com")
    var resp = request(cfg, Method.GET, "https://api.example.com/health")
    print(resp.status)
    print(String(resp.body))
```

`request()` 每次调用使用新连接。适合调用次数少、对延迟不敏感的场景。

## 配置端点

`ClientConfig` 保存一个端点的公共配置：基础 URL、超时、重试策略、认证与请求头。

```mojo
from nova.http.client import ClientConfig, Timeout, RetryPolicy

var cfg = ClientConfig("https://api.example.com")
cfg.timeout = Timeout(connect_ms=1_000, read_ms=5_000, total_ms=12_000)
cfg.retry = RetryPolicy(max_retries=3, backoff_factor=0.5)
cfg.set_header("X-Client", "nova-app")
```

`Timeout` 的三个预算分别为：

| 字段 | 含义 |
| :--- | :--- |
| `connect_ms` | TCP / TLS 握手预算 |
| `read_ms` | 每次尝试读取响应的预算 |
| `total_ms` | 整个调用（含重试与退避）的总预算；`0` 表示按重试次数推导 |

`RetryPolicy` 的 `max_retries` 指定最大重试次数，`backoff_factor` 控制退避。默认策略不重试；对 `POST` 等非幂等方法，需要显式开启才重试。

`ClientConfig` 也支持认证：

```mojo
from nova.http.auth import BearerAuth, ApiKeyAuth

cfg.apply_auth(BearerAuth("my-token"))
# 或
cfg.apply_auth(ApiKeyAuth("x-api-key", "my-key"))
```

认证在配置时应用一次，之后每次请求自动带上，不必逐次设置。

## 读取响应

响应对象包含状态码、响应头与响应体。

```mojo
var resp = request(cfg, Method.GET, "https://api.example.com/users/1")
if resp.status == 200:
    var body = String(resp.body)
    print(body)
var etag = resp.headers.get("ETag")
```

框架自动处理 `gzip`、`deflate` 与 `br`（brotli）编码：解压后返回明文字节，并把 `Content-Encoding` 改为 `identity`、`Content-Length` 改为解压后的长度。未知编码原样放行。

## 连接复用

频繁调用同一端点时，用 `request_pooled()` 复用一条 keep-alive 连接，省去每次握手：

```mojo
from nova.http.keepalive import KeepAliveConn
from nova.http.client import request_pooled, ClientConfig, Method

def main() raises:
    var pool = ArcPointer[KeepAliveConn](KeepAliveConn("api.example.com", 80))
    var cfg = ClientConfig("http://api.example.com")
    var r1 = request_pooled(pool, cfg, Method.GET, "/users/1")
    var r2 = request_pooled(pool, cfg, Method.GET, "/users/2")
```

只有当服务端明确返回 `Connection: close` 时，下一条请求才会重新建立连接。连接对象应在使用方保持长生命周期，避免反复创建。

## 重定向

客户端默认跟随重定向。可通过 `cfg.max_redirects` 控制最大跳数。池路径同样遵循同一策略，不会在遇到 `3xx` 时停在中间响应上。

## 错误与边界

- 超时、重试与退避由 `Timeout` / `RetryPolicy` 决定，调用方只看到最终响应或抛出的异常。
- `Retry-After` 响应头会被退避逻辑读取。
- 状态码 `100`、`103` 等中间响应会被自动跳过，处理器看到的是最终响应。
- `101 Switching Protocols` 表示协议升级，该连接不会回到池中复用。

## 在 Agent 工具中使用

Nova 的内置 `web_fetch` 工具使用同一套出站策略，因此超时、重试与认证行为与这里的示例一致。工具权限模型见 [AI 栈概览](ai-stack.md)。

## 相关文档

- [请求处理](requests.md)：入站请求的参数、头与体
- [响应构建](responses.md)：出站响应的构造方式
- [安全套件](security.md)：认证与凭据处理
