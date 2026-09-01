# Redis 集成（`nova.tasks` / `nova.cache`）

0.8.0 引入纯 Mojo RESP 客户端（零 Python 热路径），并在此之上实现分布式任务队列与分布式响应缓存。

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

`TaskBroker` 以 JSON 信封（id / payload / attempts / max_attempts / created_at / last_error）经 `LPUSH` / `BRPOP` 实现跨进程 / 多 worker 分布式队列——BRPOP 保证并发消费者各取不同消息：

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
app.add_middleware(CacheMiddleware.redis(url="redis://127.0.0.1:6379"))
```

Redis 自身提供共享状态 → **跨 worker / 跨进程 / 跨主机集群级缓存**（一个 worker 写入、所有 worker 命中）；过期由服务端 `SET EX` 兜底；运维 API `invalidate_key` / `invalidate_prefix`（KEYS 通配）/ `clear` / `size` / `keys`。`_cache_fn` 按 `config.backend` 分派双后端（内存 / Redis）。

测试：`tests/test_redis_broker.mojo`（24 断言，run_tests.sh 节 66，独立端口 6399 + 一次性 redis-server）与 `tests/test_redis_cache.mojo`（8 组 + 中间件全 HTTP 流 MISS→HIT→304→第二实例共享命中，run_tests.sh 节 67）。
