# 慢端点隔离：并发闸门与卸载车道

一个 60 ms 的端点，在单线程 reactor 上意味着**同一进程的其它连接要等 60 ms**。4 个并发慢请求串成一列，快请求就得排 240 ms——这不是吞吐问题，是队头阻塞。

Nova 提供三层手段，按代价从低到高：

| 手段 | 做法 | 效果 | 代价 |
| :--- | :--- | :--- | :--- |
| 多 Worker | `app.run(...) --workers N` | 损害面降到 1/N | 内存 × N，进程内仍串行 |
| 并发闸门 | `app.get(path, h, max_concurrent=8)` | 超限直接 503，不排队 | 会拒绝请求 |
| 卸载车道 | `app.raw_get(path, h)` | 慢请求移出事件循环 | 只能用纯 Mojo 子集 |

实测对比见[性能基准 · 慢端点隔离](benchmarks.md#slow-lane-baseline)：单进程下快路径 p99 从 **360.51 ms 降到 5.50 ms**。

## 1. 并发闸门（背压）

```mojo
app.get("/report", report_handler, max_concurrent=8)
```

在飞请求达到 8 个时，后续请求立即返回 `503 Service Unavailable` + `Retry-After: 1`，不再排队。这样慢端点最多占用 8 个槽位，而不是无限堆积。

要点：

- **闸门按路由注册**（`max_concurrent`），默认 0 = 不限制，行为与之前完全一致。
- **handler 抛异常也会释放槽位**——不会出现「一个 500 永久把路由降到 limit-1」。
- **多 Worker 时每进程独立计数**：`--workers 4` + `max_concurrent=8` 的实际上限是 32。
- **单线程 reactor 上请求不重叠**，所以闸门只在 handler 真并行的场景才会触发——也就是卸载车道。它主要是给卸载池加个上限，避免慢请求把池子填满。

## 2. 卸载车道（raw route）

注册为 raw 路由的端点在 worker pthread 上执行，reactor 只负责接连接：

```mojo
from nova.http import Request, Response, text


def heavy(req: Request) raises -> Response:
    # 纯 Mojo：CPU 密集计算、外部 HTTP 调用、大 JSON 变换
    return text("done")


app.raw_get("/heavy", heavy)                       # 默认 offload=True
app.raw_get("/maybe", heavy, offload=False)        # 显式内联
app.raw_get("/capped", heavy, max_concurrent=4)    # 叠加背压
app.set_offload(threads=8, capacity=64)            # 池子大小（默认 4 线程）
```

**raw 车道也是唯一能开 TLS 并发派发的车道**：`app.run(..., ssl_certfile=..., ssl_concurrent=True)` 只放行「全部路由都是 raw + 没有中间件 / hook / 静态挂载 / 异常处理器」的 app。原因就在上面那条约束里 —— 普通路由要构造 `NovaRequest` 与 DI scope，两者都会进 Python，而 Mojo 线程里碰 Python 是**挂死**而不是报错，所以宁可当场拒绝。放行后，一个卡住的 peer 不再拖住排在它后面的客户端（实测 11.6s → 212ms），数字与读法见 `docs/benchmarks.md`「3.3.0 之后：并发派发」。

### 约束（必须遵守）

raw 路由**不走 Nova 管线**，代价是这些都拿不到：

| 不可用 | 原因 |
| :--- | :--- |
| `NovaRequest` / `req.di` / `req.state` | handler 收到的是 Flare 的 `Request` |
| 中间件、before/after hooks | 链上任意一环都可能是 Python |
| ORM、session、i18n、Jinja2 模板 | 全部经 CPython |

**原因不是设计洁癖，是硬约束**：worker pthread 没有 CPython 线程状态，在上面碰 Python 是**段错误而不是异常**——不是抛一个能捕获的错，而是进程没了。而「这条管线会不会碰 Python」对 Nova 来说是**静态不可判定的**：handler、中间件、hook、异常处理器都是随手写的闭包，它们可以在任何一行 `import` 任何东西。raw 车道把这个不可判定的性质换成**按路由的契约**：注册成 raw 就得守规矩，守规矩就一定安全。

这条契约还能反过来用：**证明过一次「不碰 Python」，别处就能少付一次代价**。HTTP/3 的反应器同样是裸 pthread，它原先对**每个请求**都 `PyGILState_Ensure`（见 [docs/http3.md](http3.md)）；现在它先问一句 `NovaAppHandler.python_free(method, url)`——命中 raw 路由（或整个应用只有 raw 路由）的请求不再持 GIL；2.1 起，声明了 `python_free=True` 的普通路由也能拿到同一待遇（前提是 hook / 静态挂载 / 自定义异常处理器都没装，装的中间件也都承诺了 `python_free` —— 它们不管命中哪条路由都会跑；判定细节见 [http3.md](http3.md)）。所以 raw 车道的意义不只是「跑离 reactor 那条线程」，它也把「这个请求要不要碰 Python」从不可判定变成了一句可以问的话。

> **安全提醒**：raw 路由**完全绕过中间件链**——包括鉴权、CSRF、CORS、安全响应头。不要把敏感端点注册成 raw 路由（除非它自己做校验）。

其它边界：

- **路径精确匹配**（`METHOD /path`），不支持 `{param}` 路径参数；查询串不参与匹配。
- **池满时降级内联**（不会丢请求，只是退化）。
- 依赖 **flare ≥ 0.2.0 build 2**，升级后记得 `pixi update flare`（只变 build 号时 pixi 不会自动换）。

### 参数怎么选

- `threads`：并发慢请求的上限，不是让单个请求变快。I/O 密集可以大于核数，CPU 密集建议 ≤ 核数。
- `capacity`：同时停放的請求上限；超过就降级内联，避免无界排队。
- 配合 `max_concurrent` 使用：闸门在入池前拒绝，池子留给已被接纳的请求。

## 3. 该选哪个

- 慢端点是**数据库查询**这类走 Python 的活 → 用**多 Worker**（进程级隔离，唯一能用的手段）。
- 慢端点是**纯计算 / 外部 HTTP 调用** → 用**卸载车道**，收益最大。
- 慢端点可能被打爆 → 无论如何都加**并发闸门**，宁可 503 也不要无限排队。

## 测试

```mojo
from nova.testing import fork_offload_server, kill_forked_server

var handler = app.build_handler()
var pid = fork_offload_server(srv^, handler^, 4)
```

`TestClient` 不进 reactor 循环，测不出「handler 跑在哪个线程」；这类断言必须用 fork 出来的真实服务 + socket 驱动，参见 `tests/test_offload_lane.mojo`。
