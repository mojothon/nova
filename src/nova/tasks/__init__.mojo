"""Background task system for Nova.

Provides ``BackgroundTasks`` (collect-and-run), ``TaskRunner``
(thread-pool executor) for offloading work after the HTTP response,
``TaskScheduler`` for cron / interval periodic jobs, the Redis-backed
``TaskBroker`` / ``QueueWorker`` for durable, cross-process work queues
with a dead-letter queue, and ``TaskHistory`` for a Redis-backed execution
history (status query API) that a worker can record into automatically.

Quick start::

    from nova.tasks import BackgroundTasks, TaskRunner, TaskScheduler
    from nova.tasks.broker import TaskBroker, QueueWorker

    # Route handler — schedule work
    def handler(req) raises -> Response:
        var bg = BackgroundTasks()
        bg.add(send_email)
        # (framework runs bg.run_all() after response)
        return json_resp({"ok": True})

    # Global runner — reusable thread pool
    var runner = TaskRunner(max_workers=8)
    var future = runner.submit(heavy_work)

    # Periodic jobs — interval or cron
    var sched = TaskScheduler()
    sched.add_every(poll_fn, interval_ms=5_000)
    sched.add_cron(cleanup_fn, "*/15 * * * *")
    sched.start()

    # Durable queue (Redis) — producers and workers can live in
    # different processes / Nova workers
    var broker = TaskBroker.connect("127.0.0.1", 6379)
    broker.enqueue("jobs", {"type": "email", "to": "a@b.c"})

    var worker = QueueWorker(broker)
    worker.run_forever("jobs", handle_job)  # blocking; retries + DLQ
"""

from nova.tasks.types import (
    BackgroundTasks,
    TaskRunner,
)
from nova.tasks.scheduler import (
    TaskScheduler,
)
from nova.tasks.redis_client import (
    RedisClient,
    RespValue,
)
from nova.tasks.broker import (
    TaskBroker,
    TaskMessage,
    QueueWorker,
    ReliableQueueWorker,
)
from nova.tasks.history import (
    TaskHistory,
    TaskRecord,
    TASK_STATUS_PENDING,
    TASK_STATUS_RUNNING,
    TASK_STATUS_SUCCEEDED,
    TASK_STATUS_FAILED,
)
