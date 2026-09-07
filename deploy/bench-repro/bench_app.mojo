"""Nova benchmark harness application — self-contained copy of the kernel
entry point so third parties can reproduce the published numbers without
cloning the Nova source tree (the image only needs the published ``nova``
package from prefix.dev ``mojo-force``).

Modes (mutually exclusive):

1. ``--worker``    → Worker mode (spawned by master).
2. ``--workers N`` → Master mode (spawn N workers, SO_REUSEPORT).
3. no flag         → Single-process legacy mode.
"""

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text, json
from nova.worker import (
    is_worker_mode,
    parse_workers_arg,
    worker_count,
    cpu_count,
    spawn_workers,
    master_monitor,
)


def hello(req: NovaRequest) raises -> Response:
    """Public root route (benchmark target — framework hot path)."""
    return text("Hello, Nova!")


def health(req: NovaRequest) raises -> Response:
    """Liveness probe — JSON payload (the readiness contract)."""
    return json("{\"status\":\"ok\"}")


def _build_app() raises -> Nova:
    var app = Nova()
    app.get("/", hello)
    app.get("/health", health)
    return app^


def _print_banner(host: String, port: Int, mode: String) raises:
    print("Nova benchmark - mode:", mode)
    print("Listening on http://" + host + ":" + String(port))


def main() raises:
    # ── Worker mode ────────────────────────────────────────────
    if is_worker_mode():
        var app = _build_app()
        _print_banner("127.0.0.1", 8080, "Worker")
        app.run(
            host="127.0.0.1",
            port=8080,
            reuse_port=True,
            graceful_shutdown_ms=10_000,
        )
        return

    # ── Master mode: --workers N ───────────────────────────────
    var workers_arg = parse_workers_arg()
    if workers_arg > 0:
        var num = worker_count(workers_arg)
        print("Nova benchmark: [Master] Starting with", num, "workers")
        var workers = spawn_workers(num)
        master_monitor(workers)
        return

    # ── Single-process legacy mode ─────────────────────────────
    var app = _build_app()
    _print_banner("127.0.0.1", 8080, "Single-Process")
    app.run(
        host="127.0.0.1",
        port=8080,
        reuse_port=True,
        graceful_shutdown_ms=10_000,
    )
    print("Nova benchmark: server stopped.")
