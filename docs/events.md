# 事件总线（`nova.events`）

三条总线：`EventBus` 是进程内发布订阅；跨 worker 扇出有两条备选通道——`CrossProcessBus`（UDP 组播，不需要任何基础设施，但走不出本机）与 `RedisBus`（Redis Pub/Sub，能跨主机）。三者的处理器签名一致，同一个回调可以共用。

```mojo
from nova import EventBus                      # 顶层导出
from nova.events import CrossProcessBus, RedisBus   # 只在包里导出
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

## `RedisBus`（跨主机，走 Redis）

`CrossProcessBus` 解决的是同一件事，代价是它离不开本机：组播是 link-local 的，跨网段既不转发也不保证。**Redis Pub/Sub 版把同一套语义放到了 Redis 上** —— 同样是 fan-out、同样与 `EventBus` 的处理器签名一致，但凡是能连到同一个 Redis 的 worker 都在同一个广播域里，跨机器、跨容器都成立。

```mojo
var rbus = RedisBus("127.0.0.1", 6379, channel="nova.events")
rbus.on("room.*", py_handler)
_ = rbus.publish("room.join", payload)   # 返回听到了这条消息的订阅者数
_ = rbus.poll_once(100)                  # 收一条并分发；没消息就 False
_ = rbus.subscriber_count()              # 现在有几个 worker 在场
```

- 所有 topic 走**一个 Redis channel**，topic 放在信封里、模式匹配在客户端完成：加一个订阅不会去改服务端，一张处理器表服务所有 topic。
- 总线内部开**两条连接**：RESP2 下订阅连接只接受 SUBSCRIBE / UNSUBSCRIBE / PING / QUIT，发命令会报协议错误，所以发布与订阅不能共用一个 socket。这条边界对外不可见。
- `publish()` 的返回值是 Redis 报的**此刻**接收者数量，0 也是真答案——没人在听。
- `subscriber_count()` 是它的只读版本，用来回答「其他 worker 起来了没」，UDP 组播版没有这个可观测量。

!!! warning "投递是拉取的，没有任何后台线程"
    `CrossProcessBus` 自带接收线程，因为它的那一圈循环（socket / json / fnmatch / 回调）全在 Python 里写得出。`RedisBus` 的接收端是一个 **Mojo socket**——fd 在 `RedisClient` 里，而 Mojo 1.0 没有 `std.threading`，没有东西能在后台线程里调 Mojo 方法。**所以投递由调用方驱动**：

    - worker 里：在你自己的循环或请求路径上调 `poll_once`／`drain`。**`TaskScheduler` 帮不上忙**：它的 `add_every` 只收 Python 可调用对象，而 `poll_once` 是 Mojo 方法，Python 线程里调不到；
    - 一个专门跑总线的进程在自己的 `while True` 里调 `drain()`；
    - 测试直接调 `poll_once` / `drain`——不需要 `sleep` 等别人的线程。

    代价是延迟：消息要等下一次轮询，而不是把线程唤醒。收获是**接收路径一行 Python 都不碰**，而且 fan-out 这件事可以确定性断言（不必靠 900ms 的睡眠碰运气）。

!!! danger "Pub/Sub 不留存任何东西"
    与 UDP 那条一样是 **at-most-once**：worker 正在重启、还没起来、或者恰好在两次轮询之间，这条消息就**永远不会到**（测试里那条 `late subscriber saw nothing` 钉的就是这个）。它是扇出**信号**（WS 成员变化 / SSE 打点 / 缓存失效），不是工作队列——需要可靠投递用 `nova.tasks` 的 `enqueue_reliable`。跨进程状态的完整清单见 [worker.md](worker.md)「跨进程状态边界」。

## 什么时候用它

| 场景 | 选择 |
|------|------|
| 单进程内的解耦（ORM 事件 → 副作用） | `EventBus` |
| 多 worker 之间广播一个信号，同机、不想引入组件 | `CrossProcessBus` |
| 多 worker 之间广播一个信号，**要跨主机 / 已有 Redis** | `RedisBus` |
| 必须可靠、必须落盘、要重试 | Redis 任务队列（`nova.tasks`） |
| 面向外部消费者的事件流 | SSE（[sse.md](sse.md)）配 `SseJournal` |
