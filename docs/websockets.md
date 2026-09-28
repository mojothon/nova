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
from flare.net import SocketAddr

# 签名是 (handler, addr, num_workers)：handler 在前，地址是 SocketAddr 而非 host+port
run_ws_server_multicore(chat_handler, SocketAddr.parse("0.0.0.0:8081"), num_workers=4)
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

通道必须是**纯 Mojo** 的：`nova.tasks.RedisClient` 的 `publish` / `subscribe` / `read_subscription`（零 Python）配 `json.prelude` 编解码。框架现在提供这个接线件：**`nova.ws.WsRoomBus`**（需要 flare ≥ 0.3.0）。

它闭合了一个曾经无解的问题。flare 0.3 之前 `WsHubHandler` 只有 `on_open` / `on_message` / `on_close`，**没有 `on_tick` 之类的周期钩子**；hub 内部**确实**有周期 —— 每个 peer 一个 owner 线程，按 `poll_tick_ms`（默认 10 ms）轮询、按 `heartbeat_ms` 计时发 PING —— 但那个循环没有用户出口。于是接收侧只能挂在已有回调上：有人说话的那一刻 pump 一次，能补进别的 worker 已经发出的消息；但一个**完全静止的房间收不到** —— 没人说话、没人上下线就没有回调，也就没有 pump。而「B worker 房间里有人听着、A worker 房间里有人说话」恰恰是聊天室的常态。

flare 0.3 给 handler 加了 `on_tick`（带默认 `pass` 实现，所以不破坏任何现有 handler），由 owner 线程的 poll 循环按 `WsHubConfig.handler_tick_ms`（默认 `0` = 关闭）调用，并且是 **hub 级限流**：N 个 peer 仍然每周期只回调一次（实测 3 peer 下 8 个 tick 用 408 ms，不是 12 ms）。回调跑在回调锁内，与 `on_open` / `on_message` / `on_close` 互斥 ⇒ 能安全地读写房间成员表 —— 这正是「别的线程推不进来」的另一面。

`WsRoomBus` 包住一个 `WsRoom`，四个回调各转一手，周期的那一下交给 `pump()`：

```mojo
struct ChatHub(WsHubHandler):
    var bus: WsRoomBus

    def on_open(mut self, hub: WsHubRef, peer_id: Int) raises:
        self.bus.join(hub, peer_id)

    def on_message(mut self, hub: WsHubRef, peer_id: Int, frame: WsFrame) raises:
        if frame.opcode == WsOpcode.TEXT:
            _ = self.bus.say(frame.text_payload())

    def on_close(mut self, hub: WsHubRef, peer_id: Int) raises:
        self.bus.leave(peer_id)

    def on_tick(mut self, hub: WsHubRef) raises:
        _ = self.bus.pump()
```

```mojo
var bus = WsRoomBus.connect("lobby")        # 两条连接：一条只订阅，一条只发布
var cfg = WsHubConfig(handler_tick_ms=25)   # 不设它就是关的
```

`say()` 先本地广播（本进程的 peer 不必等 Redis 往返），再发到 Redis。Redis 会把发布回显给发送者自己，所以每条消息带 `origin`（连接的 `CLIENT ID`），pump 时把自己发的丢掉 —— 否则房间里每条消息都会出现两次。所有房间共用一个频道，房间名在消息里，按它过滤。

三条限制，都是设计如此：

- **at-most-once**：Redis pub/sub 不存东西，订阅晚一毫秒就永远看不到那条消息。聊天是对的取舍；不能丢的用 `nova.tasks`。
- **`handler_tick_ms` 就是最坏延迟**：别的 worker 说了一句话，本进程静止的房间最多等一个 tick 才听见。默认 `0` 即**关闭**，此时 `WsRoomBus` 退化成普通房间 —— 本进程的 peer 照样互相可见，只是听不到别的 worker。
- **没有 peer 时不 tick**：没有 owner 线程，就没有人去看 deadline。空房间不需要收消息，下一个 `on_open` 会 pump 一次把积压补上。

完整清单见 [多 Worker 模型](worker.md) 的「跨进程状态边界」。
