"""Background task system for Nova.

Provides ``BackgroundTasks`` (collect-and-run), ``TaskRunner``
(thread-pool executor) for offloading work after the HTTP response,
and ``TaskScheduler`` for cron / interval periodic jobs.

Quick start::

    from nova.tasks import BackgroundTasks, TaskRunner, TaskScheduler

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
"""

from nova.tasks.types import (
    BackgroundTasks,
    TaskRunner,
)
from nova.tasks.scheduler import (
    TaskScheduler,
)
