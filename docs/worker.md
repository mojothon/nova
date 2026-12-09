# 多 Worker 模型

Nova 支持多 Worker 进程模型，利用 `SO_REUSEPORT` 实现内核级连接分发，突破单核性能瓶颈。CLI 参数通过 `/proc/self/cmdline` 读取（Mojo 编译后 `sys.argv` 为空）。

> **先编译**：本页用的是仓库 demo `src/main.mojo`，它引用 PyGIL/sqlite 符号，裸 JIT 会报
> `Symbols not found: [ PyGILState_Release, PyGILState_Ensure ]`。先构建一次，下面三种模式都跑产物：
>
> ```bash
> pixi run mojo build -I src src/main.mojo -o nova-dev \
>   -Xlinker -L"$PWD/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3
> ```

## 运行时模式（三模式）

### 1. Single Process（默认）

```bash
./nova-dev
```

单进程运行，适合开发调试。无需额外参数。

### 2. Worker 模式（`--worker`）

```bash
./nova-dev --worker
```

以从属进程方式运行：当前进程作为 worker 加入由外部 master 管理的进程组，自身不承担监督职责。

### 3. Master-Worker 模式（`--workers N`）

```bash
./nova-dev --workers 4
```

当前进程成为 master，监督 N 个 worker 子进程：每 500ms 轮询 worker 存活状态，崩溃自动重启；优雅停机（SIGTERM → 等待 10s → SIGKILL）。

## Master-Worker 架构

```
┌────────────────────────────────────┐
│         Master Process             │
│  ┌──────────────────────────────┐ │
│  │     Worker Manager           │ │
│  │  poll() / spawn / restart   │ │
│  └──────────────────────────────┘ │
└────────────────────────────────────┘
           │         │         │
    ┌──────┘    ┌────┘    └──────┐
    ▼           ▼                ▼
┌────────┐ ┌────────┐     ┌────────┐
│Worker 1│ │Worker 2│ ... │Worker N│
│epoll   │ │epoll   │     │epoll   │
│SO_REUSE│ │SO_REUSE│     │SO_REUSE│
└────────┘ └────────┘     └────────┘
    │           │                │
    └───────────┴────────────────┘
           Kernel (SO_REUSEPORT)
                  │
              Port 8080
```

## 特性

- **内核级负载均衡**：`SO_REUSEPORT` 实现连接均匀分发
- **进程隔离**：Worker 崩溃不影响其他 Worker
- **自动重启**：Master 每 500ms 轮询，崩溃 Worker 自动拉起
- **优雅关闭**：SIGTERM → 等待 10s → SIGKILL
- **QPS 提升**：单 Worker 31,182，4 Worker 117,614（扩展比 3.77x，近线性）

## 跨进程状态边界（`--workers N` 必读）

`SO_REUSEPORT` 让内核按连接哈希分发，于是**同一个客户端的两次连接（含断线重连）不保证落在同一个 worker**；master 只做监督与重启，不在 worker 之间转发任何消息。因此凡是「进程内内存」里的状态，在 `--workers N` 下都只有 1/N 的视图。下面这份清单就是边界本身：

| 状态 | 默认作用域 | `--workers N` 下的语义 | 怎么办 |
|------|-----------|----------------------|--------|
| 限流（`RateLimitMiddleware`） | **每进程一份**（堆上的原子令牌槽） | 稳态配额 ≈ `N × rate`，突发 ≈ `N × burst` | 要全局配额就交给 Redis，或把需要限流的路径固定在单进程；详见 [限流](rate-limiting.md) |
| 会话（`nova.session`） | 取决于 `backend` | Redis 后端全局一致；**内存后端每进程一份**（换 worker 就掉登录态） | 多 worker 配 Redis 后端 |
| 缓存（`nova.cache`） | 取决于 `backend` | Redis 后端全局一致；`memory` 后端每进程一份（命中率随 worker 数下降），且**条目不过期、`max_entries` 不生效** | 配 Redis 后端；详见 [响应缓存](cache.md)「边界」 |
| 任务队列（`TaskBroker`） | Redis（默认 `BRPOPLPUSH` + ack；`reliable=False` 退回 `LPUSH`/`BRPOP`） | 跨进程 / 跨主机消费 | 4.0.0 起默认可靠 ⇒ handler 须幂等，升级前排空旧队列 |
| WS 房间（`WsRoom` / `WsHub`） | **进程内** | `broadcast` 只覆盖连到**同一个** worker 的 peer | **2026-09-23 起**有 `nova.ws.WsRoomBus`：本地广播照旧，同时把消息经 Redis 扇给别的 worker（要 `WsHubConfig(handler_tick_ms=N)`，默认 `0` = 关 ⇒ 就是普通房间，与 3.0 一致）。详见 [WebSocket](websockets.md) |
| SSE 重放缓冲（`SseReplayBuffer`） | **进程内** | 重连落到别的 worker 时补发不了 | 用 `SseJournal`（文件），或把 SSE 固定在单进程 |
| SSE 事件日志（`SseJournal`） | 文件 | 多进程能读同一份，但**一个文件只配一个写者** | 各写各的（仍是一文件一写者），要各份内容一致就挂 `SseJournalFanOut`：**2026-09-23 起**它把记录经 `RedisBus` 互相同步，每个文件收敛成完整流 |
| 事件总线（`nova.events.Bus`） | **进程内** | 只通知本进程的订阅者 | 换 `CrossProcessBus`（同机）或 `RedisBus`（跨主机） |
| 指标计数器（`nova.observability.metrics`） | **每进程一份** | `GET /metrics` 只反映**被轮询到的那个** worker | 抓取侧按实例聚合（Prometheus 多 target / sum） |
| 并发闸门（路由 `max_concurrent`） | 每进程计数 | 实际并发上限是 `N × 上限` | 要全局限额就按 worker 数折算 |

四条出路，代价从低到高（第 4 条只管 WS 房间）：

1. **把有状态的端点固定在单进程。** WS / SSE 单独起一个单进程服务（另一个端口），无状态 HTTP 走 `--workers N`。唯一不需要额外组件的方案，也是 `SseJournal` 那节推荐的做法。
2. **交给外部消息中间件。** NATS 做扇出，持久化与「至少一次」由它保证（要自己搭一个）。**Redis 那条不用外挂了**：`nova.events.RedisBus` 把 Pub/Sub 扇出做成内置总线（2026-09-23 起），与下面第 3 条同语义、能跨主机。
3. **用内置的 `nova.events.CrossProcessBus`（UDP 组播）。** 它是 **at-most-once**：适合 WS 房间广播、SSE tick、缓存失效信号这类「丢一次只是少一次推送」的信号；不适合「漏一条就错」的场景，也不跨主机（组播是 link-local）。
4. **WS 房间用内置的 `nova.ws.WsRoomBus`。** 上面三条是通用答案，WS 房间现在有专门的接线件：成员表只活在 hub 回调里，所以扇出只能挂在回调上 —— 而回调只在有帧到达时发生，一个没人说话的房间永远不会被叫醒。`WsRoomBus` 要的是 flare 0.3 的 `on_tick`（hub 的周期出口），在它里面 pump 远端消息。同样是 at-most-once，且**房间没有 peer 时不 tick**（没有 owner 线程就没有人看 deadline）。

`CrossProcessBus` 与 `RedisBus` 是**同一件事的两种运输方式**，处理器签名一致，换过去只改构造那一行。区别只有三处：组件依赖（无 vs Redis）、广播域（本机 vs 凡 connected 到这个 Redis 的进程）、以及谁来驱动投递（前者自带接收线程；后者要由你的循环或请求路径调 `poll_once` —— 它的接收端是一个 Mojo socket，Mojo 1.0 没有 `std.threading`，而 `TaskScheduler` 的 `add_every` 只收 Python 可调用对象，同样驱动不了）。两者都不留存任何东西：**接收方不在场（重启中、还没起来、恰好在两次轮询之间）就永远收不到那条消息**。选型表见 [事件总线](events.md)「什么时候用它」。

WS 房间那一侧见 [WebSocket](websockets.md)，SSE 续传那一侧见 [生产工具箱](production-toolkit.md)。

## 使用方式

```bash
# 主从监督模式（推荐，SO_REUSEPORT 内核分发）
./nova-dev --workers 4

# 从属 worker 模式
./nova-dev --worker

# 启动脚本（默认 NOVA_BIN=./nova-dev）
NOVA_BIN=./nova-dev bash start_workers.sh
```

## 技术实现

### 进程管理

基于 Python `subprocess.Popen` 创建 Worker 子进程，Master 通过 `os` 模块管理进程生命周期。

### Worker 启动

Worker 继承父进程环境变量（用于共享库发现），通过 `/proc/self/cmdline` 读取 CLI 参数（Mojo 编译后 `sys.argv` 为空）。

### 端口复用

所有 Worker 共享同一个端口，内核通过哈希算法将连接分发给不同的 Worker：

```mojo
app.run(host="0.0.0.0", port=8080, reuse_port=True)
```

### 配置文件

```bash
# start_workers.sh
export NOVA_WORKERS=4
export NOVA_HOST=0.0.0.0
export NOVA_PORT=8080
```
