# 生产工具箱 (Production Toolkit)

0.7.0 起，Nova 补齐了面向生产部署的六个能力块：阻塞 handler 线程池隔离、跨 worker 事件广播、Cron/定时任务调度、SSE 断点续传、WSGI/ASGI 网关桥、纯 Mojo SQLite FFI 驱动。本文按使用场景逐一说明。

## 阻塞 handler 线程池隔离（`nova.concurrent.run_blocking`）

Nova 反应器每 worker 单线程：handler 内任何阻塞 syscall（数据库查询、磁盘 I/O、同步上游请求）都会冻结该 worker 正在服务的全部连接。`run_blocking` 基于 Flare 的 `block_in_pool` 把阻塞调用移到新 pthread，与池内其他调用并行执行。

```mojo
from nova.concurrent import run_blocking

def handler(req) raises -> Response:
    var rows = run_blocking[List[Row]](
        lambda: db.query("SELECT ..."),  # 阻塞调用移到新线程
    )
    return json_response(rows)
```

- 进程级并发上限（`MAX_BLOCKING_POOL`）与 Flare 池共享，fan-out 突发不会线程爆炸。
- 配套 `Cancel` / `CancelCell`：`Cancel.never()` 为永不取消的占位；预取消的调用立即抛错。
- 阻塞线程不持有 Python GIL；涉及 `PythonObject` 互操作的工作请走 `nova.tasks.TaskRunner`。
- 连接级隔离请叠加多 worker 模式（`nova run --workers N`），SO_REUSEPORT 由内核分发连接。

## 跨 worker 事件广播（`nova.events.CrossProcessBus`）

多 worker 模式下每个 worker 是独立进程，进程内 `EventBus` 的事件无法到达其他 worker。`CrossProcessBus` 用 loopback UDP 组播补齐跨进程扇出：所有 worker 在同端口加入同组播组，`publish()` 广播到全部 worker。

```mojo
from nova.events import CrossProcessBus

# 每个 worker 启动时：
var bus = CrossProcessBus(port=47357)
bus.on("order.*", handle_order_event)   # glob 语义与 EventBus 一致
bus.start()

# 任意 worker 的 handler 内：
bus.publish("order.created", order_data)  # 送达所有 worker
```

- 有损设计（at-most-once）：适用于 WS 房间成员、SSE tick、缓存失效等信号，不用于可靠队列。
- `start()` 幂等；`stop()` 清空并 join 收包线程；socket 绑 `0.0.0.0` + `SO_REUSEADDR` 支持多 worker 共享端口。

## Cron / 定时间隔调度（`nova.tasks.TaskScheduler`）

在后台任务系统之上增加周期执行：固定间隔或五段 cron 表达式，到期任务提交到内部 `ThreadPoolExecutor`。

```mojo
from nova.tasks import TaskScheduler

var sched = TaskScheduler(max_workers=4)
sched.add_every(poll_fn, interval_ms=5_000)   # 每 5 秒
sched.add_cron(cleanup_fn, "*/15 * * * *")    # 每 15 分钟
sched.start()
```

Cron 语法（五段：分 时 日 月 周，周日=0）：每字段支持 `*`、`*/n`、`a,b`、`a-b`、`a-b/n`。handler 抛异常只丢该 tick 不杀循环；cron 前瞻上限 5 年；`stop()`（或 struct deinit）关线程。

## SSE 断点续传（Last-Event-ID）

`nova.http.sse` 提供带事件 id 的帧、请求续传点解析与有界重放缓冲：

```mojo
from nova.http.sse import sse_event_with_id, sse_resume_id, SseReplayBuffer

# 带 id 的帧（产出 "id: <id>\ndata: <payload>\n\n"）
var ev = sse_event_with_id("evt-42", "hello")

# 请求侧续传点：优先 Last-Event-ID 头，回落 lastEventId 查询参数
var last_id = sse_resume_id(req)

# 有界 FIFO（默认 256，超出丢最旧）
var buf = SseReplayBuffer()
buf.push(sse_event_with_id("evt-1", "a"))
buf.replay_after(last_id, channel)  # 命中后重放；未知 id 全量补发；空 id 不重放
```

`NovaRequest` 透传白名单已含 `Last-Event-ID` 头。

### 事件落盘（`SseJournal`）：重连能续，重启也能续

`SseReplayBuffer` 活在进程内存里——客户端**断线重连**能补齐，**服务重启**就什么都没了。`SseJournal` 把同一套语义写进文件，于是 `Last-Event-ID` 早于本进程的客户端也能被接上：

```mojo
from nova.http.sse import SseJournal, sse_event_with_id

var journal = SseJournal("/var/lib/myapp/sse.log")   # 默认保留 1024 条
journal.append(sse_event_with_id("evt-42", "hello"))
journal.replay_after(sse_resume_id(req), channel)    # 与 SseReplayBuffer 同签名

# 也可以一步做完：推给在线连接 + 记进日志
journal.push_and_record(sse_event_with_id("evt-43", "world"), channel)
```

与 `SseReplayBuffer` 逐条对齐：不认识的 id 视为全量补全（宁可重发，不可漏发）、空 id 不重放、**没有 id 的事件不入库**（它没有续传点可选）。超过 `max_events` 丢最旧的。

它不是 WAL，也不做跨进程加锁——**一个文件只配一个写者**。多 worker（`--workers N`）下每个进程各有各的文件，或者干脆把 SSE 固定在单进程上。被截断的尾行与解析不出来的行会被跳过（进程完全可能死在半行上），一个坏字节不会毁掉整份历史。

这里的进程边界值得单独说清：续传点（`Last-Event-ID`）是客户端给的，但**补发它的人必须是写这份状态的那个进程**。`SseReplayBuffer` 活在进程内存里，重连被内核分到另一个 worker 就补不出来（不认识的 id 会退化成全量补发，宁可重发不可漏发，但内容未必是同一份）；`SseJournal` 换成文件后可读共享，代价是写者只能有一个。完整清单（含 WS 房间、指标计数器、并发闸门）见 [多 Worker 模型](worker.md) 的「跨进程状态边界」。

## WSGI/ASGI 网关（`nova.gateway.WSGIApp` / `ASGIApp`）

把现成 Python WSGI/ASGI 应用挂到 Nova 路由上，桥回 `flare.Response`（入口是 `app.any`，
**任意方法**都能进 —— 细节见 [网关专页](gateway.md)）：

```mojo
from nova.gateway import WSGIApp, ASGIApp

def legacy(req: NovaRequest) raises -> Response:
    var gw = WSGIApp(flask_app)
    return gw.handle(req)

app.any("/legacy", legacy)      # GET 之外的方法也进这个应用
```

旧版本这里写着「挂不上路由」：一是当时确实没有任意方法的注册入口（2026-09-20 的 `app.any`
补上了），二是误以为 `handle()` 需要 request 的所有权 —— 事实是 `gw.handle(req)` 一直能编译
能跑，编译不过的是 `gw.handle(req^)`。两处都已更正。

WSGI 侧按 PEP 3333 构建 environ（`wsgi.input` 为 BytesIO、`HTTP_*` 头映射、`CONTENT_TYPE`/`CONTENT_LENGTH` 特判），收集 start_response status/headers 并拼接 body；ASGI 侧按 ASGI 3.0 构建 scope，`receive()` 返回单 `http.request`，`asyncio.run()` 驱动协程后重组 `http.response.start` + `http.response.body`。两条路径都映射回 `flare.Response`（状态码 + 头 + 字节体）。

## 纯 Mojo SQLite FFI 驱动（`nova.orm.SQLiteFFIDriver`）

零 Python 依赖直连 libsqlite3，作为 `DatabaseDriver` trait 的实现可用于 ORM：

```mojo
from nova.orm import SQLiteFFIDriver

var driver = SQLiteFFIDriver()
var db = driver.connect("sqlite:///app.db")   # 打开即 WAL + foreign_keys
```

- `executemany` 走 ctypes 一次性序列化 + 纯 Mojo 绑定循环：10k 行批插约 14.9ms（Python sqlite3 基线 4.9ms），相比 Python 逐参数互操作提速约 80 倍。
- 类型覆盖 int64 / float / text(UTF-8) / blob / null，事务与错误路径齐全。
- 注意：JIT（`mojo run`）无法解析 libsqlite3 符号，需 `mojo build -Xlinker -lsqlite3` 构建。

## 部署前预检（`nova serve --doctor`）

一次调用输出一份 JSON 报告，回答一个问题：**现在 `nova serve` 能不能起得来**。

> **前置条件**：`nova` 可执行文件不在发布包 PATH 中，直接敲会 `command not found`。
> 用 `nova create` 生成的工程已自带 CLI wrapper，直接 `pixi run cli serve --doctor` 即可。
> 仓库源码或自建 wrapper 场景则按 [deployment.md 的「部署前预检」段](deployment.md) 编译；
> 下面用 `$CLI` 代指那份二进制。预检必须走 `pixi run`（否则 `mojo` 不在 PATH，
> `compiler` 项会误报 fail），且 wrapper 必须 `exit(run_cli())` 传递退出码，
> 否则失败时 shell 仍拿到 0、`&&` 门禁形同虚设。

```bash
pixi run $CLI serve --doctor                      # 默认 src/main.mojo:8080
pixi run $CLI serve --doctor --port 9000 --workers 4
pixi run $CLI serve --doctor && pixi run $CLI serve   # 作为部署门禁
```

报告结构：

```jsonc
{
  "platform":    { "os": "linux", "cpu_cores": 8, "cwd": "...", "compiler": "..." },
  "interpreter": { "version": "3.14 ...", "prefix": "...", "in_pixi_env": true,
                   "libpython": ".../lib/libpython3.14.so.1.0", "libpython_found": true },
  "app":         { "entry": "src/main.mojo", "found": true, "declares_app": true,
                   "serves_app": true, "routes": 2, "raw_routes": 0,
                   "offload": false, "imported": false, "inspected": "static" },
  "topology":    { "host": "127.0.0.1", "port": 8080, "workers": 1, "mode": "single",
                   "reuse_port": true, "graceful_shutdown_ms": 10000,
                   "tls": false, "offload": false, "offload_threads": 4 },
  "checks":      [ { "name": "port-free", "status": "fail",
                     "detail": "something is already accepting connections on 127.0.0.1:8080 — the bind would fail",
                     "fix": "stop the stale process or start on another port (--port <n>)" } ],
  "summary":     { "pass": 16, "warn": 0, "fail": 1 },
  "ok": false, "exit_code": 1
}
```

覆盖的检查：`entry-file`、`app-declared`、`app-served`、`routes-registered`、`interpreter`、`interpreter-version`、`libpython`、`link-path`、`pixi-env`、`compiler`、`port-range`、`port-free`、`host-exposure`、`workers`、`reuse-port`、`graceful-shutdown`、`offload-pool`。

三条纪律保证了它可以放心跑在生产机器上：

- **不 bind**：端口只用一次出向 `connect()` 探测，既不抢占运行中的服务，也不会留下监听套接字。
- **不 fork**：连 shell 都不起，一个子进程都不会有。
- **不二次 import**：应用**从不**被编译或执行，入口文件只当文本读（`app.imported` 恒为 `false`）。导入一次的診断工具会把模块级副作用多跑一遍，那是把诊断变成事故。

退出码与真实启动一致：`0` = 所有阻塞项通过（启动会继续），`1` = 至少一项会让 `nova serve` 停下。`status` 为 `warn` 不影响退出码——它表示"能起来，但不是你想要的那样"（例如 `--workers` 超过核数、多 worker 没开 `reuse_port`、绑定 `0.0.0.0`）。

配套的两条启动语义（同一次改动引入）：

1. **ready 日志行在应用 import 成功之后才打印**。launcher 会探端口直到应用真的 accept（默认 10s 超时），期间若 worker 已退出则直接报 `Startup FAILED: ... never accepted a connection (worker exit code: N)`，不再先骗一句 "Nova is running"。
2. **退出码透传**：构建失败返回 `1`，正常运行期间 worker 的非零退出码原样返回——`nova serve` 以应用的退出方式退出。

顺带修掉两个会让上面两条失真的问题：`Nova.run()` 的构建命令现在带上 `-I src` 与 `-Xlinker -L<sys.prefix>/lib -lpythonX.Y`（否则链接必挂在 `undefined reference to PyGILState_Ensure`），`--host/--port` 现在通过 `NOVA_HOST` / `NOVA_PORT` 传给子进程（`src/main.mojo` 与 `nova create` 模板均已读取），否则ready 行报的端口并不是应用真正绑定的端口。
