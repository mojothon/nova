# 静态文件服务

Nova 的 `StaticFiles` struct 提供生产级静态文件服务能力，支持 MIME 检测、路径安全、缓存控制和索引文件。

## 快速开始

```mojo
from nova.http.static import StaticFiles

var app = Nova()

# 将 public/ 目录挂载到 /static 路径下
app.mount_static("/static", StaticFiles("public/"))

# 带缓存策略（秒）
app.mount_static("/assets", StaticFiles("assets/", cache_seconds=86400))
```

请求 `GET /static/style.css` → 返回 `public/style.css`。

## 构造函数参数

| 参数 | 类型 | 默认值 | 说明 |
|------|------|--------|------|
| `base_dir` | String | 必填 | 本地文件目录路径 |
| `cache_seconds` | Int | `0` | `Cache-Control: public, max-age=N` 的秒数；`0` 表示 `no-cache` |
| `index` | String | `"index.html"` | 目录索引文件；空字符串关闭（目录请求返回 404） |

## MIME 类型自动检测

基于文件扩展名自动设置 `Content-Type`，支持 30+ 类型：

| 扩展名 | Content-Type |
|--------|-------------|
| `.html` | text/html |
| `.css` | text/css |
| `.js` | application/javascript |
| `.json` | application/json |
| `.png` | image/png |
| `.jpg`, `.jpeg` | image/jpeg |
| `.svg` | image/svg+xml |
| `.woff2` | font/woff2 |
| `.wasm` | application/wasm |

## 路径安全

自动拒绝包含 `..` 的路径遍历攻击，返回 403：

```
GET /static/../../../etc/passwd → 403 Forbidden
```

## 目录索引

设置 `index` 参数后，访问目录时自动返回索引文件：

```mojo
app.mount_static("/", StaticFiles("public/", index="index.html"))
# GET / → public/index.html
# GET /about → public/about/ + index.html（如果 about/ 是目录）
```

## 条件请求（ETag / 304）

每个响应都带 `ETag`，`StaticFiles` 自动处理 `If-None-Match`：

```
GET /static/app.js                → 200 + ETag: "3f2a…"
GET /static/app.js                → 304（请求带 If-None-Match: "3f2a…"）
GET /static/app.js                → 304（请求带 If-None-Match: *）
```

要点：

- validator 是**内容哈希**（`nova.http.negotiation.content_etag`，FNV-1a/64），不是常见的 `size-mtime`。原因是 Mojo 1.0 的 `std.os.path` 只有 `getsize`，没有 `stat` / `mtime`；要拿修改时间只能走 Python。内容哈希不需要额外 syscall，而且能区分"改了内容但长度没变"。
- 因此 **304 仍然会读一次文件**（先算哈希才知道能不能复用）。这不是零成本，只是省掉了传输。
- 哈希**不是密码学强度**：能写文件的人可以构造碰撞。用于重新验证足够，用于完整性校验则不行。

## 字节范围（Range / 206 / 416）

单区间 `Range` 请求按 RFC 9110 处理，支持的三种写法：

| 请求头 | 结果 |
|--------|------|
| `Range: bytes=0-99` | `206` + `Content-Range: bytes 0-99/N` |
| `Range: bytes=100-` | `206`，到文件末尾 |
| `Range: bytes=-100` | `206`，最后 100 字节 |
| `Range: bytes=500-600`（超出文件） | `416` + `Content-Range: bytes */N` |
| `Range: bytes=0-9,20-29`（多区间） | 忽略，按 `200` 返回全文 |
| `Range: items=0-5`（非字节单位） | 忽略，按 `200` 返回全文 |

语义上的两个取舍（有意如此）：

- **多区间不实现**，而不是"只返回第一个区间"。`multipart/byteranges` 是一个真特性，假装支持而只给一段是在骗客户端。
- **不可满足的范围先于条件请求判定**：带 `If-None-Match` 且命中、同时 range 越界时，答案是 `416` 而不是 `304`——`416` 信息量更大，客户端缓存的那份副本对这个问题没有参考价值。
- 所有响应都带 `Accept-Ranges: bytes`，包括 `304` 和 `416`。

!!! note "诚实说明"
    当前 `Range` 是"读完整个文件再切片"，因为 Mojo 1.0 没有可移植的 seek；内存占用与不带 range 的请求相同。行为正确，但不是内存最优——超过几十 MB 的资源请交给 CDN。

## HEAD 请求

`HEAD /static/x` 与 `GET` 给出**相同的响应头**，但**不发送 payload**（RFC 9110 §9.3.2）——`Content-Length` 是 GET 本该声明的那个长度，不是 0。`Range` 与 `If-None-Match` 照常参与判定，所以 `HEAD` 也可能得到 `206`（此时 `Content-Length` 是切片长度）或 `304`，只是都不带 body。

!!! note "为什么 body 一定不发"
    HEAD 带 payload 会让 keep-alive 连接错帧：多出来的字节会被客户端当成下一个响应的开头——HTTP/1.1 没有逐响应分隔符，一旦错位，这条连接上后面每一个响应都跟着错位。

    这不是推理，是实测：`tests/test_static_range_wire.mojo` 在**同一条 socket** 上背靠背发 `HEAD` 与 `GET`，再按字节偏移断言第二份响应的状态行紧贴第一份的头块；另用裸 socket 确认头块之后**一个字节都没有**。把丢 body 的逻辑改回去重跑，断言打印的就是 `0123456789HTTP/1.1 200 OK`——泄漏的十个字节正好趴在下一个状态行前面。（`TransportClient` 看不见这一幕：它对 HEAD 的读法本来就是停在头块，因此「服务端多发字节」与「没多发」在它眼里一模一样。）

    所以 `StaticFiles` 先按 GET 构造完整响应，再丢掉 body 并重新声明 `Content-Length`。后者要生效依赖 flare ≥ 0.2.0 build 3——无载荷的响应采用 handler 声明的长度，而不是按（空）body 重新算成 0。

## 多目录挂载

```mojo
app.mount_static("/static", StaticFiles("dist/"))
app.mount_static("/media", StaticFiles("uploads/", cache_seconds=3600))
```

## 路由优先级

静态文件检查在路由匹配**之前**执行：URL 命中前缀后由挂载点接管，不再进入路由器——哪怕文件并不存在（此时直接 404，不会回退给路由）。

```mojo
app.mount_static("/api", StaticFiles("data/"))     # 命中 /api/* 的所有请求
app.get("/api/users", list_users)                  # /api/users 永远走不到这里
```

## 静态文件与中间件链

挂载点是**洋葱的核心**，不是旁路：文件在最内层读取，响应再穿回外层。所以压缩、CORS、安全响应头、自定义中间件都会作用在静态响应上，中间件也可以在文件被打开之前就作答（401 / 429 / preflight）。详见[中间件体系](middleware.md#静态挂载也在链内)。

```mojo
app.mount_static("/static", StaticFiles("public/"))          # 默认 middleware=True
app.mount_static("/hot", StaticFiles("dist/"), middleware=False)  # 退出：只走 after_request
```

`middleware=False` 用于热点目录：省掉每请求的 `NovaRequest` 包装与整条链的开销，代价是上面那些能力全部失效。没有注册任何中间件时，所有挂载点自动走这条快路径。
