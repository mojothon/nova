# 响应缓存（`nova.cache`）

在中间件层做整份响应的 GET 缓存：命中直接回缓存体，带 `ETag`，客户端二次请求带 `If-None-Match` 时回 **304**。两个后端可选——进程内 Python dict（默认）和跨进程共享的 Redis。

```mojo
# nova-smoke
from nova import Nova, CacheMiddleware, CacheConfig

def main() raises:
    var app = Nova()
    var cache = CacheMiddleware.production(ttl_sec=30)
    app.add_middleware(cache.install())
    # app.run(port=8080)   ← 真正启动时打开这一行
```

## 三个预设

| 构造 | 用途 |
|------|------|
| `CacheMiddleware.permissive(ttl_sec=60)` | 默认TTL 60 秒，只缓存 200 |
| `CacheMiddleware.production(ttl_sec=30, max_entries=5000)` | 更保守的 TTL，200 与 304 都算可缓存 |
| `CacheMiddleware.redis(host, port, key_prefix, ttl_sec)` | 后端切到 Redis，条目在所有 worker / 主机间共享 |

三者都返回一个 `MiddlewareHandler`（`.install()`），按普通中间件挂上去即可。也可以先手搓配置再构造：

```mojo
# nova-smoke
from nova import Nova, CacheMiddleware, CacheConfig

var app = Nova()
var cfg = CacheConfig.permissive(ttl_sec=120)
cfg.exclude_paths.append("/admin")      # 子串匹配,见下方边界
cfg.vary_headers.append("Accept-Language")
var cache = CacheMiddleware(cfg)
app.add_middleware(cache.install())
```

`CacheConfig` 字段（默认值见括号）：`ttl_seconds`(60)、`max_entries`(1000)、`cacheable_methods`(GET)、`cacheable_statuses`(200)、`etag_algorithm`(`sha256`，也可 `md5` / `body_hash`)、`exclude_paths`(空)、`vary_headers`(空)、`backend`(`memory`)、`redis_host`、`redis_port`(6379)、`redis_key_prefix`(`nova:cache:`)。

## 命中时发生了什么

- 命中且请求带 `If-None-Match` 且值等于缓存 ETag → **304**，只有 `ETag` 与 `Cache-Control`，没有响应体。
- 命中但没有条件头 → 回缓存体，带 `X-Cache: HIT`。
- 未命中 → 走 handler，若状态码在 `cacheable_statuses` 里则入缓存，响应带 `X-Cache: MISS`。

三种情况都会带上 `Cache-Control: public, max-age=<ttl>`。ETag 由响应体算出来（`generate_etag(body)` 也可单独用），因此**同 URL 不同响应体不会串味**，反过来体变一次 ETag 就变一次。

## 键怎么算

`_build_cache_key` 由请求 URL 加上 `vary_headers` 里指定的那些请求头拼成。`vary_headers` 为空时，同一 URL 的所有请求头差异都不参与键计算——这正是服务端渲染了多语言/A-B 版本却共用一个键的经典事故来源，用了 vary 才拆得开。

## 两个后端，同一套表面

`ResponseCache`（内存）与 `RedisResponseCache`（Redis）的写入与失效 API 是刻意对齐的；**读**接口不一样，而且理由值得知道：内存后端的条目就在本进程的 Mojo 值里，`lookup()` 直接把它交出来；Redis 后端的条目在别的进程里，取出来必然要说 Python，所以它仍是 `get()` 返回 Python dict。

```mojo
# nova-smoke
from std.collections import List
from nova.cache import ResponseCache

var store = ResponseCache()               # 进程内的那一份
var key = "GET /thing"
var etag = '"abc123"'
var body = List[UInt8]()
var ctype = "text/plain"
store.set(key, etag, body, ctype, 200, 30.0)
var hit = store.lookup(key)               # Optional[CacheEntryData]
if hit:
    print(hit.value().etag)
store.invalidate_key(key)
store.invalidate_prefix("GET /api/")      # 前缀失效
store.clear()
_ = store.size()
_ = store.keys()
```

## 边界（读完再用）

- **进程内后端是每进程一份**：多 worker 模式下同一个 URL 在每个 worker 各缓存一份，失效操作只影响当前进程。要"失效一处、处处生效"请用 Redis 后端，或参考 [worker.md](worker.md) 的跨进程状态清单。
- **进程内后端的 TTL 与 `max_entries` 现在是真在生效的**（2026-09-20 之前两者都是死的 —— 详见 [roadmap V2-07](plans/roadmap-v2.md)）：取条目时若发现已过期，按**未命中**处理并顺手删掉，于是 `ttl_seconds` 到点之后的下一次请求是真的重新算的；超过 `max_entries` 时淘汰**最久未用**的那条（读和写都算用过，store 自己维护着这条顺序），默认 1000，传 `0` 表示不限制。`size()` / `keys()` 先清过期再报数，所以它们给的一直是存活条目 —— 跟 Redis 后端同一个口径。
- **还有两处粒度上的实话**：① 内存后端进程级共享的那份住在固定地址的 `mmap` 家（见 `nova.cache.store`，2026-09-29 之前是挂在 `sys` 上的 Python dict），而上限是跟着**请求**走的 ⇒ 两个挂载配了不同 `max_entries` 时生效的是最后一个写者的上限（条目本来就是共享的，这不是新增的问题，已在 `_mem_cache` 的 docstring 里写明）；② `max_entries` 只管进程内这份，Redis 后端的淘汰归 Redis 自己的 `maxmemory` 策略，`set()` 依旧走带 EX 的 SET、到期由 Redis 兜住。另外：曾经导出的 `CacheEntry` 是个**零调用点的空壳**（`is_expired()` 从没被调用过），已在 5.0.0 删除 —— 真正的条目类型只有 `CacheEntryData` 一个。
- **`exclude_paths` 是子串匹配**：`req.url.find(pat) != -1` 即跳过，`/api` 会连 `/foo/api-ish` 一起排除。写这里的时候按"子串"而不是"前缀"来想。
- **只缓存 GET**（默认），且只有命中 `cacheable_statuses` 的响应才入库；带 `Cache-Control: no-store` 的响应不会被特殊照顾——要排除就写进 `exclude_paths`。
- **内存后端全程纯 Mojo**，命中一次约 1 µs（2026-09-29 之前约 100 µs，大头是每请求编译 Python 源码），所以它敢承诺 `python_free`（前提是路由也声明了自己纯，且装的中间件都作了同样的承诺）；**Redis 后端要跨进程说话，必然碰 Python，所以它沉默**（沉默不是承诺），整条链路因此回到 Python-bound。追求极致 QPS 的路径见 [slow-endpoints.md](slow-endpoints.md)。
