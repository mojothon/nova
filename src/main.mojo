"""Minimal runnable entry point for the Nova framework.

This is the *framework demo* entry shipped with the kernel repo — it only
registers a hello and a health route so CI (zero-warning gate, benchmark)
and quick manual checks can exercise the full Nova facade closure.

The complete sample application (multi-tenant middleware, auth, CRUD, SSE,
WebSocket, LLM, Agent, OpenAPI) has been moved out of the kernel into the
standalone ``nova-demo`` repo (see ../nova-demo/src/main.mojo).

Run modes (mutually exclusive):

1. ``--worker``     → Worker mode (spawned by master).
2. ``--workers N``  → Master mode (spawn N workers, monitor).
3. no flag          → Single-process legacy mode.
"""

from std.os import getenv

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
    """Public root route (also used by the benchmark gate)."""
    return text("Hello, Nova!")


def health(req: NovaRequest) raises -> Response:
    """Liveness probe — JSON payload (the CI readiness contract)."""
    return json("{\"status\":\"ok\"}")


def _build_app() raises -> Nova:
    var app = Nova()
    app.get("/", hello)
    app.get("/health", health)
    return app^


def _print_banner(host: String, port: Int, mode: String) raises:
    print("Nova (minimal demo) - mode:", mode)
    print("Listening on http://" + host + ":" + String(port))
    print("Routes: /  /health")


def _resolve_host() -> String:
    """Bind host: ``NOVA_HOST`` when the launcher set it, else loopback.

    ``nova serve --host …`` exports NOVA_HOST before spawning the app,
    so an entry that hardcodes a host would silently ignore the CLI.
    """
    return getenv("NOVA_HOST", "127.0.0.1")


def _resolve_port() -> Int:
    """Bind port: ``NOVA_PORT`` when the launcher set it, else 8080."""
    try:
        return Int(getenv("NOVA_PORT", "8080"))
    except:
        return 8080


def main() raises:
    var host = _resolve_host()
    var port = _resolve_port()

    # ── Worker mode ────────────────────────────────────────────
    if is_worker_mode():
        var app = _build_app()
        _print_banner(host, port, "Worker")
        app.run(
            host=host,
            port=port,
            reuse_port=True,
            graceful_shutdown_ms=10_000,
        )
        return

    # ── Master mode: --workers N ───────────────────────────────
    var workers_arg = parse_workers_arg()
    if workers_arg > 0:
        var num = worker_count(workers_arg)
        print("Nova: [Master] Starting with", num, "workers (CPU cores:", cpu_count(), ")")
        var workers = spawn_workers(num)
        master_monitor(workers)
        return

    # ── Single-process legacy mode ─────────────────────────────
    var app = _build_app()
    _print_banner(host, port, "Single-Process")
    app.run(
        host=host,
        port=port,
        reuse_port=True,
        graceful_shutdown_ms=10_000,
    )
    print("Nova: [Server] Server stopped.")
