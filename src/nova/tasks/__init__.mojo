"""Background task system for Nova.

Provides ``BackgroundTasks`` (collect-and-run) and ``TaskRunner``
(thread-pool executor) for offloading work after the HTTP response.

Quick start::

    from nova.tasks import BackgroundTasks, TaskRunner

    # Route handler — schedule work
    def handler(req) raises -> Response:
        var bg = BackgroundTasks()
        bg.add(send_email)
        # (framework runs bg.run_all() after response)
        return json_resp({"ok": True})

    # Global runner — reusable thread pool
    var runner = TaskRunner(max_workers=8)
    var future = runner.submit(heavy_work)
"""

from nova.tasks.types import (
    BackgroundTasks,
    TaskRunner,
)
