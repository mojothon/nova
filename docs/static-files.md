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

## 条件请求（ETag / Last-Modified / 304）

两条轴都支持，按 RFC 9110 §13.2.2 的优先级：**客户端同时发两个头时，ETag 说了算**——ETag 不匹配就是不匹配，不能用一个"看起来挺新"的日期把它救回来。

```
GET /static/app.js                → 200 + ETag: "3f2a…" + Last-Modified: Sun, 09 Sep 2001 01:46:40 GMT
GET /static/app.js                → 304（请求带 If-None-Match: "3f2a…"）
GET /static/app.js                → 304（请求带 If-None-Match: *）
GET /static/app.js                → 304（请求带 If-Modified-Since: Sun, 09 Sep 2001 01:46:40 GMT）
GET /static/app.js                → 200（If-Modified-Since 早于文件时间）
```

`Last-Modified` 与文件大小同出一次 `stat`，不额外花代价。时间精度是**秒**：`std.os.stat` 没有 `st_mtime`，但有 `st_mtimespec`，其 `_CTimeSpec` 暴露 `tv_sec`。（`std.os.path` 确实没有 `getmtime`，所以别去那里找。）

校验器有三种，用 `etag=` 选：

| `etag=` | 校验器 | 代价 | 代价换来的东西 |
|---------|--------|------|----------------|
| `"content"`（默认） | 内容哈希 FNV-1a/64，**强**校验器 | 每个请求要让整份文件的字节过一遍哈希 | 改了内容但长度没变也能发现；`206` 上的校验器描述的是整份表示，`If-Range` 才成立 |
| `"size-mtime"` | `W/"<长度>-<mtime>"`，**弱**校验器 | 一次 `stat`，不读文件 | 304 / 416 / HEAD 一次读都不做，`Range` 只剩一次 seek；同长改写**且**改在同一秒内才看不见 |
| `"size"` | `W/"<十六进制长度>"`，**弱**校验器 | 同样一次 `stat` | 同上，但**任意**同长改写都看不见——留给 mtime 会撒谎的文件系统（归档恢复、`cp -p`、保留时间戳的构建缓存） |

```mojo
# 大文件目录：不值得为每个 304 读一遍
app.mount_static("/video", StaticFiles("video/", etag="size-mtime"))
```

要点：

- 默认仍是 `content`：它扛得住 `size-mtime` 扛不住的那一刀——同长、同秒、内容不同。弱校验器是"换性能"的选择，不是免费升级。
- `size` / `size-mtime` 的弱是**字面意义上的弱**：内容改了但长度（和秒）没变时，下一次重新验证会说"没变"。适合"文件靠部署整体替换"或"`Cache-Control` 已经把风险圈住"的场景，不适合"同长修改必须立刻可见"的场景。
- 内容哈希**不是密码学强度**：能写文件的人可以构造碰撞。用于重新验证足够，用于完整性校验则不行——那是 SRI 的活，不是 ETag 的。
- 无论哪种校验器，`304` 和 `HEAD` 都只算校验器、不构造 payload：命中的那一趟不会把文件读进内存。`etag="content"` 仍然要逐字节过哈希（强校验器按定义描述整份表示），`size` / `size-mtime` 连读都不读。
- 非 `GET` / `HEAD` 的请求不看条件头：一个"要改东西"的请求带上 `If-None-Match` 不是在做重新验证，回 `304` 等于把请求吞掉。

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

!!! note "一次请求读多少"
    大小和 mtime 同出一次 `stat`，所以 `416`（请求不存在的字节）一次读都不做——顺带一提，它也不带 `ETag`：为了回答一个"什么都要不到"的请求去把整份文件哈希一遍，是不该让廉价请求买到的放大（RFC 9110 §15.5.17 在这里要的是 `Content-Range`，不是校验器）。

    `Range` 用 `seek` 定位后只读那一段：1 GiB 文件里取 1 KiB 就是 1 KiB 的读，不是读 1 GiB 再丢掉大半。（`open` 的句柄**有** `seek`；没有 `getmtime` 的只是 `std.os.path`。）

    唯一的例外是默认的内容校验器：强校验器描述整份表示，所以 `206` 仍然要让每个字节过一遍哈希——但**只保留**要发回去的那一段，内存是切片，不是整份文件。连这一遍都想省，用 `etag="size-mtime"`。

## HEAD 请求

`HEAD /static/x` 与 `GET` 给出**相同的响应头**，但**不发送 payload**（RFC 9110 §9.3.2）——`Content-Length` 是 GET 本该声明的那个长度，不是 0。`Range` 与 `If-None-Match` 照常参与判定，所以 `HEAD` 也可能得到 `206`（此时 `Content-Length` 是切片长度）或 `304`，只是都不带 body。

!!! note "为什么 body 一定不发"
    HEAD 带 payload 会让 keep-alive 连接错帧：多出来的字节会被客户端当成下一个响应的开头——HTTP/1.1 没有逐响应分隔符，一旦错位，这条连接上后面每一个响应都跟着错位。

    这不是推理，是实测：`tests/test_static_range_wire.mojo` 在**同一条 socket** 上背靠背发 `HEAD` 与 `GET`，再按字节偏移断言第二份响应的状态行紧贴第一份的头块；另用裸 socket 确认头块之后**一个字节都没有**。把丢 body 的逻辑改回去重跑，断言打印的就是 `0123456789HTTP/1.1 200 OK`——泄漏的十个字节正好趴在下一个状态行前面。（`TransportClient` 看不见这一幕：它对 HEAD 的读法本来就是停在头块，因此「服务端多发字节」与「没多发」在它眼里一模一样。）

    所以 `HEAD` 从一开始就不读 payload：`StaticFiles` 只声明 GET 本该声明的那个 `Content-Length`（全文长度，或切片长度），body 是空的。丢 body 的那层逻辑仍然保留着当兜底——万一哪条路径还是构造了 payload，它会在发出去之前被丢掉。声明的长度要生效依赖 flare ≥ 0.2.0 build 3——无载荷的响应采用 handler 声明的长度，而不是按（空）body 重新算成 0。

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

挂载点是**洋葱的核心**，不是旁路：文件在最内层读取，响应再穿回外层。所以压缩、CORS、安全响应头、自定义中间件都会作用在静态响应上，中间件也可以在文件被打开之前就作答（401 / 429 / preflight）。详见[中间件体系](middleware.md#static-mount-in-chain)。

```mojo
app.mount_static("/static", StaticFiles("public/"))          # 默认 middleware=True
app.mount_static("/hot", StaticFiles("dist/"), middleware=False)  # 退出：只走 after_request
```

`middleware=False` 用于热点目录：省掉每请求的 `NovaRequest` 包装与整条链的开销，代价是上面那些能力全部失效。没有注册任何中间件时，所有挂载点自动走这条快路径。
