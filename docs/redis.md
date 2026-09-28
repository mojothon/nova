# Redis 集成（`nova.tasks` / `nova.cache` / `nova.events`）

0.8.0 引入纯 Mojo RESP 客户端（零 Python 热路径），并在此之上实现分布式任务队列与分布式响应缓存。Redis 现在承载三类跨进程能力：任务队列（含 2026-09-23 的 reserve→ack 可靠路径）、响应缓存 / 会话存储，以及 **2026-09-23 起**作为跨 worker 事件总线的运输层（`nova.events.RedisBus`，Pub/Sub 扇出，见 [事件总线](events.md)「RedisBus」）。后续小节按这个顺序走。

## 纯 Mojo Redis 客户端（`nova.tasks.RedisClient`）

基于 libc socket FFI（`socket/connect/send/recv/close/inet_pton/htons`，仿 SQLiteFFI 风格），RESP 编解码覆盖 simple / error / integer / bulk / array / nil 全类型：

```mojo
from nova.tasks import RedisClient

var r = RedisClient.connect("127.0.0.1", 6379)
_ = r.ping()                    # Bool
_ = r.set("k", "v")             # Bool（也支持带 EX TTL 的 SET）
var v = r.get("k")              # Optional[RespValue]
_ = r.lpush("q", "job-1")
```

客户端采用显式 `close()` 生命周期（Mojo move 语义下自动析构关闭 fd 会双重 close，docstring 已注明）。`from_fd(fd)` / `fd()` 支持跨请求复用已停靠的连接。

## 分布式任务队列 + 死信队列（`TaskBroker` / `QueueWorker`）

`TaskBroker` 以 JSON 信封（id / payload / attempts / max_attempts / created_at / last_error）实现跨进程 / 多 worker 分布式队列。**4.0.0 起默认走 reserve → ack**：取任务是 `BRPOPLPUSH`，消息留在服务端直到被 `ack`，并发消费者各取不同消息，worker 中途被杀只损失一个可见性超时：

```mojo
from nova.tasks import TaskBroker, QueueWorker, TaskMessage

# 生产者
var broker = TaskBroker.connect("127.0.0.1", 6379)
broker.enqueue("emails", '{"to": "a@b.c", "subject": "hi"}')

# 消费者（broker 转移给 worker；如需继续入队,请先完成 enqueue）
var worker = QueueWorker(broker^, "emails")
worker.run_forever(lambda msg: send_email(msg.payload))
```

- 失败自动重试：handler 返回 `False`（或抛错）→ `attempts+1` 重新入队；达 `max_attempts` 自动转入 `<queue>:dlq` 死信队列。
- 运维 API：`pending(queue)` / `dlq_size(queue)` / `peek_dlq(queue)` / `flush(queue)`。
- `run_forever` 支持堆上 atomic stop 标志优雅停止；`process_once` 单步消费便于测试。

### 可靠队列（`enqueue_reliable` / `reserve` / `ack`）

**4.0.0 之前**这条路径是 `BRPOP`：消息弹出即离开队列，handler 还没跑完 `pending()` 已经是 0，所以 **worker 中途被杀＝任务永久消失**（🟧 [V2-17](plans/roadmap-v2.md)，已在 4.0.0 结算）。要回退到它就建 broker 时传 `reliable=False`。

**换路径不必换 API 名字**（3.2.0 起可选，**4.0.0 起这就是默认**）：可靠 broker 上下面这些**同名方法**整条走 reserve→ack —— `enqueue` / `consume` / `retry_or_dlq` / `pending` / `flush` 调用方一行不改，任务不再丢：

```mojo
var broker = TaskBroker.connect("127.0.0.1", 6379, reliable=True)

var id = broker.enqueue("emails", payload, max_attempts=3)   # 同 enqueue_reliable
var msg = broker.consume("emails")                           # 同 reserve：取走但**不删除**
handle(msg.value())
broker.ack(msg.value())                                      # ack 之后才真正离开队列
```

**4.0.0 起默认就是 `True`**：翻这个是行为变更（弹出即删 ⇒ 未 ack 会被重新投递，handler 必须幂等），所以它等到了一个 MAJOR。要旧行为就传 `reliable=False`；走默认的请配 `ReliableQueueWorker`（成功自动 ack、失败按 attempts 记账）—— 用普通 `QueueWorker` 也行，4.0.0 起它在可靠 broker 上处理成功后会自动 ack。**升级前把队列排空**：两条路径的键空间不共用，旧路径上的存量任务新默认看不到。

需要一边入队、一边对 ack 时机做精细控制时，用这条**显式的可靠路径**：

```mojo
from nova.tasks import TaskBroker, ReliableQueueWorker

# 生产者 —— API 形状与 enqueue 相同
var id = broker.enqueue_reliable("emails", '{"to": "a@b.c"}', max_attempts=3)

# 消费者 —— 成功即自动 ack；失败走 attempts 递增，耗尽进 <queue>:dlq
var worker = ReliableQueueWorker(broker^, "emails")
worker.run_forever(handle_email)
```

也可以手动精细控制：

```mojo
var msg = broker.reserve("emails", timeout_sec=5, visibility_timeout_sec=30)
if msg is not None:
    handle(msg.value())
    broker.ack(msg.value())            # 只有 ack 之后任务才真正离开队列
```

键布局（与默认路径完全隔离，互不干扰）：

| 键 | 内容 |
| :-- | :-- |
| `<queue>:r` | 待取任务的 **id** 列表（`BRPOPLPUSH` 的源） |
| `<queue>:r:inflight` | 已取出、未 ack 的 id 列表 |
| `<queue>:r:msg` | `id → 信封正文` 哈希 |
| `<queue>:r:lease` | `id → 可见性超时截止时刻`（epoch 秒） |
| `<queue>:dlq` | 死信队列 —— **两条路径共用**，既有运维工具无需改动 |

取任务是 `BRPOPLPUSH`：**弹出与入 processing 是原子的**，不存在「消息已消失但没人处理」的中间态。之后：

- **`ack(msg)`** 先删 lease（停止计时）再移出 flight，保证并发回收不会把正在 ack 的任务判为超时。
- **`reclaim_expired(queue)`** 把超时未 ack 的 id 放回就绪列表。`ReliableQueueWorker` 每 `reclaim_interval_sec`（默认 10s）自动扫一次；**缺失 lease 的 id 同样视为可回收** —— 那是 worker 死在 `BRPOPLPUSH` 与写 lease 之间的窗口，不回收它就永久卡住。
- **`fail_reliable(msg, error)`** 处理 handler 失败：`attempts+1`，未耗尽则重回就绪队列，耗尽则进 DLQ（与默认路径的记账规则一致）。
- 观测：`pending_reliable(queue)` / `inflight(queue)`；清理：`flush_reliable(queue)`（**不动 DLQ** —— 它是两条路径共用的）。

两条诚实的限制：

1. **at-least-once，不是 exactly-once。** `reclaim_expired` 是「读一遍 + 逐个 `LREM` 抢占」，多个 worker 同时扫不会重复移动同一个 id（`LREM` 是守卫），但一个跑得特别慢的 handler 可能看到任务被重新投递 —— handler 要保持幂等。
2. **崩溃残留是 id，不是任务。** `ack` 三步非原子，最坏情况是 flight 里留下一个没有正文的 id（可被观测到，任务本身没有重复投递）。宁可残留不可重复 —— 这是刻意的选择。

## 任务执行历史与状态查询（`TaskHistory`）

`TaskHistory` 与 `TaskBroker` 共享同一 Redis，为每条任务持久化执行记录（queue / payload / status / attempts / created·started·finished 时间戳 / 时长 / 错误 / worker），并维护全局最新优先索引与按状态索引——全部复用 `RedisClient` 既有命令（SET / GET / LPUSH / LREM / LRANGE / LLEN / KEYS），零 RESP 扩展，键统一 `nova:tasks:history:*` 前缀。`QueueWorker` 传入 `history` 后自动记录 running → succeeded / failed：

```mojo
from nova.tasks import (
    TaskBroker, QueueWorker, TaskHistory,
    TASK_STATUS_FAILED,
)

var history = TaskHistory.connect("127.0.0.1", 6379)
var worker = QueueWorker(broker^, "mailer", history^)  # 自动记录生命周期
worker.run_forever("emails", send_email)

# 查询：按状态 / 队列过滤,新→旧分页
var failed = history.query(status=TASK_STATUS_FAILED, limit=20)
var n = history.count(status=TASK_STATUS_FAILED)
var rec = history.get("task-123")  # Optional[TaskRecord]
```

- 生命周期写入：`record` / `record_started` / `record_succeeded` / `record_failed`；`duration_ms` 未显式给出时按 started_at / finished_at 自动推导。
- 查询：`get(task_id)` 单条；`query(status=…, queue=…, limit=…, offset=…)` 新→旧分页；`count(status=…, queue=…)`；`clear()` 清空（维护）。
- 状态常量：`TASK_STATUS_PENDING / RUNNING / SUCCEEDED / FAILED`；`record` 亦接受自定义状态字符串。

## 分布式响应缓存（`RedisResponseCache`）

把 `RedisClient` 接入缓存层，实现 PLAN「可插拔缓存后端（内存 / Redis）」的 Redis 后端——条目 JSON 序列化（shape 与内存后端一致：etag / body / content_type / status / ttl / cached_at），键统一 `nova:cache:` 命名空间前缀：

```mojo
from nova.cache import CacheMiddleware, CacheConfig
from nova.cache.redis_cache import RedisResponseCache

# 预设：Redis 后端（每个 worker 进程持一条连接，fd 停靠 sys 槽位跨请求复用）
# 预设收 host / port（不是 url）—— 每个 worker 进程持一条连接
app.add_middleware(CacheMiddleware.redis(host="127.0.0.1", port=6379))
```

Redis 自身提供共享状态 → **跨 worker / 跨进程 / 跨主机集群级缓存**（一个 worker 写入、所有 worker 命中）；过期由服务端 `SET EX` 兜底；运维 API `invalidate_key` / `invalidate_prefix`（KEYS 通配）/ `clear` / `size` / `keys`。`_cache_fn` 按 `config.backend` 分派双后端（内存 / Redis）。

测试：`tests/test_redis_broker.mojo`（24 断言，run_tests.sh 节 66，独立端口 6399 + 一次性 redis-server）与 `tests/test_redis_cache.mojo`（8 组 + 中间件全 HTTP 流 MISS→HIT→304→第二实例共享命中，run_tests.sh 节 67）。
