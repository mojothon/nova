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

## 房间广播（WsRoom）

`WsRoom` 采用 cooperative drain 模式实现房间级消息广播：

```mojo
from nova.ws.room import WsRoom, broadcast_to_room

# 每个连接的处理函数
def room_ws(mut conn: WsConnection) raises -> None:
    var room = WsRoom("lobby")

    # 加入房间
    room.join(mut conn)

    # 广播消息
    room.broadcast("新用户加入了房间")

    while True:
        var msg = conn.recv()
        if msg == "":
            break
        # 广播给房间其他成员
        room.broadcast(msg, exclude_sender=False)
        # 拉取并发送队列中的消息
        room.drain(mut conn)

    # 离开房间
    room.leave(mut conn)
    room.broadcast("用户离开了房间")
```

**WsRoom API**：

| 方法 | 说明 |
|------|------|
| `room.join(mut conn)` | 加入房间 |
| `room.leave(mut conn)` | 离开房间 |
| `room.broadcast(msg, exclude_sender=True)` | 广播消息到所有成员 |
| `room.drain(mut conn)` | 消费并发送当前连接的队列消息 |
| `room.member_count()` | 返回成员数量 |
| `room.members()` | 返回成员身份列表 |

**便捷函数**：

```mojo
# 在任意 handler 中向指定房间广播
broadcast_to_room("lobby", "系统消息：服务即将重启")
```

**Architecture Note**：由于 Mojo 1.0b2 中 `WsConnection` 为不可拷贝的 `Movable` 类型，WsRoom 使用 peer address 身份标识 + Python 消息队列的 cooperative drain 模式。消息通过 `drain()` 方法消费发送，而非主动推送。对于高并发场景，建议使用 Redis 或 NATS 作为消息中间件。
