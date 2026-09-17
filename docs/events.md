# 事件总线（`nova.events`）

两条总线：`EventBus` 是进程内发布订阅，`CrossProcessBus` 是多 worker 之间的 UDP 组播扇出。两条的处理器签名一致，同一个回调可以两边共用。

```mojo
from nova import EventBus                      # 顶层导出
from nova.events import CrossProcessBus        # 只在包里导出
```

## `EventBus`（进程内）

处理器是 **Python 可调用对象**，按事件名的 glob 模式注册；`emit()` 时以 `handler(pattern, data)` 被调用：

```mojo
var bus = EventBus()
bus.on("user.created", py_handler)     # handler(pattern, data)
bus.on("user.*",  py_audit_handler)    # 通配："user.created" 也会命中
bus.emit("user.created", payload)      # 同步调用所有匹配的处理器
bus.off("user.*", py_audit_handler)    # 注销；没找到就是空操作
_ = bus.handler_count()
```

要点：

- **模式是 glob**（`user.*` 这类前缀通配），由 `_glob_match` 判定；只有不含通配符时才等价于精确匹配。
- **同步调用**：`emit()` 返回时处理器已经跑完；处理器里的慢活会拖慢发布方。
- **单个处理器抛错被吞**：异常被逐个 catch 掉，不影响其余处理器运行，也不会冒泡到 `emit()` 的调用方——这是 pub/sub 的契约，代价是订阅者的失败日志里看不到东西，需要自己在处理器里记录。
- `EventBus.default()` 取一个共享的默认总线实例。

!!! note "多 worker 下 `EventBus` 只能看见自己"
    `--workers N` 时每个 worker 是独立进程，一边 `emit` 的事件不会被另一边注册的处理器收到。需要跨 worker 就用下面的 `CrossProcessBus`。

## `CrossProcessBus`（跨 worker）

```mojo
var xbus = CrossProcessBus(port=47357)
xbus.on("room.*", py_handler)
xbus.start()                              # 起接收线程（幂等）
xbus.publish("room.join", payload)        # 所有 worker 都会收到
xbus.stop()                               # 停 loop 并 join
_ = xbus.is_running()
_ = xbus.port()
```

- 每个 worker 在**同一个端口**上构造并加入同一 multicast 组，`publish()` 扇出到全部 worker。
- 接收线程按与 `EventBus` 一致的 glob 语义投递到本地处理器表。
- socket 绑 `0.0.0.0` 并设了 `SO_REUSEPORT/SO_REUSEADDR`，所以多个 worker 可以共享端口。
- `start()` 幂等；析构时尽力停线程，但**别依赖析构**——显式的 `stop()` 才是可靠的生命周期。

!!! warning "这条通道会丢消息"
    底层是 UDP：**至多一次**（at-most-once）的扇出信号，不是持久队列。适合 WS 房间成员变化、SSE 打点、缓存失效这类"丢了可以自愈"的信号；要可靠投递请用 Redis 队列（[redis.md](redis.md)）。

## 什么时候用它

| 场景 | 选择 |
|------|------|
| 单进程内的解耦（ORM 事件 → 副作用） | `EventBus` |
| 多 worker 之间广播一个信号 | `CrossProcessBus` |
| 必须可靠、必须落盘、要重试 | Redis 任务队列（`nova.tasks`） |
| 面向外部消费者的事件流 | SSE（[sse.md](sse.md)）配 `SseJournal` |
