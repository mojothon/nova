# WebSocket

Nova 支持独立的 WebSocket 服务，提供连接管理和房间广播功能。

## WebSocket 服务器

启动 WebSocket 服务：

```mojo
from nova.ws import run_ws_server

def handle_ws(mut conn: WsConnection) raises -> None:
    # 读取客户端消息
    var msg = conn.recv()      # 阻塞读取
    conn.send(msg)             # Echo 回客户端

# 启动 WebSocket 服务器
run_ws_server("0.0.0.0", 8081, handle_ws)
```

处理多帧消息：

```mojo
def chat_handler(mut conn: WsConnection) raises -> None:
    while True:
        var msg = conn.recv()
        if msg == "":
            break              # 连接关闭
        conn.send("收到: " + msg)
```

## 多核 WebSocket 服务器

```mojo
from nova.ws import run_ws_server_multicore

run_ws_server_multicore("0.0.0.0", 8081, chat_handler, workers=4)
```

## 事件驱动房间（WsRoom,hub 模型）

flare 0.2 起，WebSocket 服务器为**并发事件驱动 hub**（`WsHub`）：每个连接由独立 owner 线程服务，`WsHubHandler` 回调（`on_open`/`on_message`/`on_close`）由 hub 串行化，`WsHubRef` 提供线程安全的 `send_text`/`broadcast_text`/`close_peer`。`WsRoom` 是构建在 hub 上的房间：**成员以 hub 的 `peer_id` 标识**，广播直接推送（无 drain），断连自动退房。

房间与 handler 同生命周期，在回调内使用（flare 已串行化回调，房间无需自锁）：

```mojo
from nova.ws import (
    WsRoom, WsHub, WsHubConfig, WsHubHandler, WsHubRef,
    WsFrame, WsOpcode,
)
from flare.net import SocketAddr

struct ChatHub(WsHubHandler):
    var room: WsRoom

    def __init__(out self, var room: WsRoom):
        self.room = room^

    def on_open(mut self, hub: WsHubRef, peer_id: Int) raises:
        self.room.join(hub, peer_id)          # 入房(记录 hub)

    def on_message(mut self, hub: WsHubRef, peer_id: Int, frame: WsFrame) raises:
        if frame.opcode == WsOpcode.TEXT:
            _ = self.room.broadcast(frame.text_payload())  # 全房推送

    def on_close(mut self, hub: WsHubRef, peer_id: Int) raises:
        self.room.leave(peer_id)              # 断连自动退房

var hub = WsHub.bind(SocketAddr.unspecified(9002))
hub.serve_hub(ChatHub(WsRoom("lobby")), WsHubConfig())
```

**WsRoom API**：

| 方法 | 说明 |
|------|------|
| `room.join(hub, peer_id)` | 将 peer 加入房间（幂等；首次 join 记录 hub 地址） |
| `room.leave(peer_id)` | 移除 peer（不存在则 no-op；在 `on_close` 调用） |
| `room.broadcast(msg) -> Int` | 向所有成员推送文本帧，返回投递数（deliver-or-drop） |
| `room.member_count()` | 返回成员数量 |
| `room.peer_ids()` | 返回成员 peer id 快照 |

**跨线程推送**：房间是回调绑定的——hub 回调运行于 flare 线程，Python 运行时不可达，因此房间状态为纯 Mojo、不使用 Python dict。若需从其他线程向连接推送，使用线程安全的 `WsHubRef`：

```mojo
# 任意线程:向 hub 全部连接推送
hub.broadcast_text("系统消息:服务即将重启")
```

## 服务端心跳（WsHeartbeat）

默认的 `WsHubConfig()` **不开心跳**：一个不告而别的 peer（断电、NAT 静默丢表、笔记本合盖）不会留下任何痕迹，只能等内核的 TCP 超时把它收走——默认两小时量级。在那之前它仍占着每个房间的名额，广播照给它发一份。生产环境请把策略显式交给 `serve_hub`：

```mojo
from nova.ws import WsHeartbeat

var cfg = WsHeartbeat(interval_ms=15_000, timeout_ms=45_000).to_hub_config()
hub.serve_hub(ChatHub(WsRoom("lobby")), cfg^)
```

| 参数 | 默认 | 含义 |
|------|------|------|
| `interval_ms` | 30_000 | 多久给每个 peer 发一次 PING |
| `timeout_ms` | 90_000 | 静默多久判定死亡（发 CLOSE + 摘出房间 + `on_close`） |

`WsHeartbeat.off()` 显式关掉心跳，等价于旧的 `WsHubConfig()`。三个不变量会直接拒绝配置：有 `timeout_ms` 却没有 `interval_ms`、期限短于两个间隔（一次抖动就误杀）、负数。

两处语义值得记住：

- **PONG 与数据帧同样续命**，所以一个只收不发的客户端不会被误杀。
- 活跃时钟只在 `recv()` **真正解出一帧**之后刷新。socket 可读只是"有事件"——对端半关时的 POLLHUP 也"可读"，那不是活着的证据；把时钟放在 `recv()` 之前会让死连接变成永远不会死的连接。

`to_hub_config()` 会把 poll tick 压到 `min(1000, interval_ms)`（flare 的 poll 上限是 1000 ms），心跳比轮询还密没有意义。需要 flare ≥ 0.2.0 build 4。

**Architecture Note**：hub 模型下房间无协作 drain——广播直接投递，与对端是否主动 `recv()` 无关；断连 peer 在 `on_close`（槽位已注销后）退出房间，不再投递。房间状态为**进程内**（与 hub 一致）。

**多进程边界（`run_ws_server_multicore` / `--workers N`）**：每个进程有各自的 hub 与各自的房间成员表，因此 `room.broadcast()` 只能覆盖连到**同一个**进程的连接——聊天室里两个人是「同房间」还是「同房间但不同进程」，决定于内核把连接分给了谁。`member_count()` 同理，是本进程的计数。要跨进程扇出，先看清一个硬约束：**hub 回调跑在 flare 用 `pthread_create` 直接起的线程上，那里调 Python 会崩解释器**（`nova/ws/room.mojo` 里记的是 Python 3.14 上实测的结果）。所以 `nova.events.CrossProcessBus` 与 `RedisBus` 都不能在 `on_open` / `on_message` / `on_close` 里用 —— 两者的发送路径都走 Python（socket / json）。要用它们，只能从**别的线程**（比如 HTTP 请求线程）推给 `WsHubRef`，而房间成员表在这边、那边拿不到 ⇒ 这条路需要你自己维护一个跨线程的房间成员视图。

在回调里做扇出，通道必须是**纯 Mojo** 的：`nova.tasks.RedisClient.publish()` 配 `json.prelude` 的 `dumps`（零 Python），接收侧同样用 `RedisClient.read_subscription()` 在非阻塞超时下泵一次，再交给房间本地广播。框架目前**没有**提供这个接线件，原因在 flare 那一侧，已经核实过：

- `WsHubHandler` 只有 `on_open` / `on_message` / `on_close` 三个回调，**没有 `on_tick` 之类的周期钩子**；
- hub 内部**确实**有周期 —— 每个 peer 一个 owner 线程，按 `poll_tick_ms`（默认 10 ms）轮询，并按 `heartbeat_ms` 计时发 PING —— 但这个循环只在线程内部，**没有用户出口**；
- `WsHubRef`（唯一能跨线程用的句柄）只有 `send_text` / `send_binary` / `close_peer` / `broadcast_text` / `broadcast_binary`，既没有 tick，也没有 `connection_ids`。

所以接收侧只能挂在已有回调上：**有人说话的那一刻** pump 一次，能把别的 worker 已经发出的消息补进来；但一个**完全静止的房间收不到** —— 那边没人说话、没人上下线，就没有回调发生，也就没有 pump。而「B worker 房间里有人、A worker 房间里有人说话」恰恰是聊天室的常态 ⇒ 这是半解，不是跨进程房间。

真正闭合它需要 flare 给 handler 加一个周期回调（三个现有方法都带默认 `pass` 实现，加一个默认实现的 `on_tick` 不破坏现有 handler），再由 nova 在这个回调里 pump。在那之前：要么接受上面的半解，要么把 WS 固定在单进程。完整清单见 [多 Worker 模型](worker.md) 的「跨进程状态边界」。
