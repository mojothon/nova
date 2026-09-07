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

**Architecture Note**：hub 模型下房间无协作 drain——广播直接投递，与对端是否主动 `recv()` 无关；断连 peer 在 `on_close`（槽位已注销后）退出房间，不再投递。房间状态为进程内（与 hub 一致）；无 server 心跳（flare 0.2 v1 限制）：死连接在读写失败时清理并触发 `on_close`。高并发/多进程场景请使用 Redis 或 NATS 等消息中间件做跨进程扇出。
