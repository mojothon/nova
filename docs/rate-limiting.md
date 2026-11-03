# 限流（`RateLimitMiddleware`）

一个**令牌桶**：`rate` 是令牌回来的速度（每秒），`burst` 是桶的容量 —— 也就是可以背靠背花掉多少个。桶空了就拒，并给被拒的请求带上 `Retry-After`。

```mojo
from nova import Nova, RateLimitMiddleware

var rl = RateLimitMiddleware(rate=100, burst=20)
app.add_middleware(rl.install())
app.get("/api/search", search)
```

中间件拦截每一条请求：先按「距上次记账过了多久 × `rate`」把桶补回去（补到 `burst` 为止），再用一次 compare-exchange 花掉一个令牌 —— 桶里不足一个令牌就返回 429。令牌按纳秒计数（一个令牌 = `TOKEN_ONE`），所以补桶是一次乘法：请求路径上没有浮点。分桶模式下另有一次对 `STRIPES`（1024，2 的幂）取模来定位槽位，编译成一次掩码。

## 构造参数

| 参数 | 默认 | 含义 |
|------|------|------|
| `rate` | 100 | 每秒补回的令牌数 —— 稳态放行的速度 |
| `burst` | 20 | 桶容量，即可背靠背花掉的令牌数 |
| `status_code` | 429 | 被限时的状态码 |
| `message` | 429 的 problem 文档 | 被限时的响应体；**默认值**才按 `application/problem+json` 发 |
| `per_client` | False | 每个客户端地址一个桶（默认全进程共用一个） |

默认响应体本身就是一张 problem 文档，和其他默认错误同构：

```json
{"type":"about:blank","title":"Too Many Requests","status":429}
```

被限时的响应总带 `Retry-After: 1` 和 `Content-Length`；`Content-Type` 取决于 body 归谁：默认 `message` 按
`application/problem+json` 发，你自己传了 `message` 就按普通 JSON 发（`application/json; charset=utf-8`）。
判定方式是「body 是否等于默认值」——换掉文案就等于换掉了类型，这一点没法从内容里猜。

## 四个值得知道的现实（照着实现写，不按理想写）

!!! note "`rate` 与 `burst` 现在是两件事"
    稳态放行速度 = `rate`，背靠背能过多少 = `burst`。改之前只读 `burst`（窗口固定 1 秒），`rate` 存进配置却没人取 —— 那时 `burst` 才是每秒上限，调 `rate` 什么都不变；现在调小 `rate`，稳态放行量跟着变小（`tests/test_middlewares.mojo` 的 `test_ratelimit_rate_sets_the_refill_speed` 用手工时钟钉住这件事）。这是 2.0 的行为变更，迁移口径见 [迁移指南](migration-guide.md)。

!!! warning "per-client 分桶是显式开关，而且按客户端地址"
    `per_client=True` 才分桶，默认仍是全进程一个桶 —— 不同 IP、不同用户、不同 API key 的请求互相挤占。key 取的是 `client_ip()`：**在反向代理后面必须先 `app.set_trusted_proxies(...)`**，否则所有请求的 key 都是代理那一个 IP（`client_ip()` 默认返回 peer 并忽略 `X-Forwarded-For`，那是防伪造，不是 bug）。

    桶放在一张**固定 1024 槽**的表里（线性探测 4 步），没有锁也不会扩容：同时活跃的不同客户端数超过槽位时有人会被挤掉 —— 被挤掉的那个客户端下一跳重新认领另一条槽位，并拿到一只**重新装满**的桶。也就是说挤兑本身会退还配额，这正是「槽位不够时限流变松」的原因。这是固定表的诚实后果，不是 bug。

    槽位已从 64 抬到 **1024**（24 KiB，`.install()` 里一次分配，不进请求路径）。旧值下 200 个客户端只能占住 80 条槽位 —— 也就是说多数客户端在互相挤，而每次挤掉都是一次配额重置，per-client 限流在真实客户端规模下形同虚设；1024 槽下同样 200 个客户端占满 200 条，不再互挤。上限依然存在（固定表总有一个），只是移到了单个 worker 现实里看不到的规模。要做精确按 key 的限流（比如按 API key、按租户），仍然得放到 Redis 侧，或者自己写一个中间件按 key 持有各自的桶。

!!! note "`Retry-After: 1` 是算出来的，不是占位符"
    请求只在桶里不足一个令牌时被拒，而 `rate >= 1` 时一秒补回来的必然 ≥ 一个令牌 —— 所以「等 1 秒再来」永远够用，不需要把等待时间算到第几位小数。

!!! warning "抢令牌连输 4 次也会 429 —— 即使桶里还有令牌"
    花令牌是「读 → 算 → compare-exchange」，失败重来，最多 `CAS_RETRIES = 4` 次；4 次都被人抢先，这个请求就按限流拒绝。同一个桶上的并发越高，这种假阳性越多 —— 全局模式只有一个桶，正好是最坏情况；分桶模式把并发摊到 1024 条槽上，基本见不到。方向上是安全的（宁可错拒不可错放），但突发流量里的 429 可能混着几百微秒后就该放行的请求，别把它当成精确的配额账本。

## 多 worker 下

令牌槽是堆上的一组原子 slot（load/store 带 acquire/release，消费用 compare-exchange）。地址由 `.install()` 分配；worker 是 master 用 `subprocess` 拉起的独立进程（每个都带 `--worker`），子进程里重新构建 app、各自 install 一次，所以每个 worker 分到的是自己那份 —— 进程之间不共享。也就是说 **`--workers N` 时总配额是每进程一份**：挂 `rate=100` 起 4 个 worker，服务端稳态能吃到的接近 400/s。想要全局配额请把它放到 Redis 侧，或者把需要限流的路径固定跑在单进程上（见 [worker.md](worker.md)）。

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
