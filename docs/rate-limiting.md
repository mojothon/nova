# 限流（`RateLimitMiddleware`）

模块 docstring 写的是"令牌桶"，但**实际实现是一个每秒窗口计数器**：窗口内的计数超过上限就拒，同时给被拒的请求带上 `Retry-After`。

```mojo
from nova import Nova, RateLimitMiddleware

var rl = RateLimitMiddleware(rate=100, burst=20)
app.add_middleware(rl.install())
app.get("/api/search", search)
```

中间件拦截每一条请求：先原子自增共享计数单元，再看当前 1 秒窗口是否已经越过倒计时——越过就重置窗口并放行，否则拿自增后的值与上限比，超限者返回一个 429。

## 构造参数

| 参数 | 默认 | 含义 |
|------|------|------|
| `rate` | 100 | 名义上的每秒请求数 |
| `burst` | 20 | 允许突发的最大请求数 |
| `status_code` | 429 | 被限时的状态码 |
| `message` | `{"error":"Too Many Requests"}` | 被限时的响应体 |

被限时的响应会带上三个头：`Content-Type: application/json; charset=utf-8`、`Content-Length`、`Retry-After: 1`。

## 当前的三个现实（照着实现写，不按理想写）

!!! warning "`rate` 目前不参与判定"
    请求路径只读 `burst`：计数超过 `burst` 就限流，窗口长度固定为 1 秒。`rate` 会被存进配置（`RateLimitConfig.rate`）但没有任何地方取用它。也就是说 **`burst` 才是每秒上限**——想放行更多请把 `burst` 调大；调 `rate` 不会改变行为。

!!! warning "没有按客户端分桶的开关"
    计数单元由中间件实例在 `.install()` 时分配，进程内全局共享。**所有请求共用同一个桶**：来自不同 IP、不同用户、不同 API key 的请求会互相挤占。早期 docstring 里出现过 `key_extractor=` 形参，实现从未落地——要做 per-IP / per-token 限流，得自己写一个中间件按 key 持有各自的桶。

!!! note "滑窗边界是瞬时切换，不是平滑放行"
    窗口到期时计数被重置为 1，旧窗口的配额不会"结转"。所以一个稳定的、恰好等于上限的流量也可能在窗口切换的瞬间被拒一下。

## 多 worker 下

计数单元是堆上的一组原子 slot（load/store 带 acquire/release，`fetch_add` 做自增）。它的地址由 `.install()` 分配，而 install 发生在 `fork` **之后**，所以每个 worker 分到的是自己那份 slot——进程之间不共享。也就是说 **`--workers N` 时总配额是每进程一份**：挂了 `burst=20` 起 4 个 worker，服务端能吃到的瞬时量接近 80。想要全局配额请把它放到 Redis 侧，或者把需要限流的路径固定跑在单进程上（见 [worker.md](worker.md)）。

## 放置位置

中间件顺序决定它保护到哪里——越靠前覆盖的请求越多（未命中的 404 也被算进去），越靠后越贴近业务。把它放在鉴权之后、业务之前是常见选择：

```mojo
var rid = RequestIDMiddleware()
var rl = RateLimitMiddleware(rate=100, burst=20)
var compress = CompressionMiddleware()
app.add_middleware(rid.install()^)
app.add_middleware(rl.install())
app.add_middleware(compress.install()^)
```

顺序的地基见 [middleware.md](middleware.md)：洋葱模型，`static` 挂载在最内层，中间件可以在文件被打开**之前**就回 429。
