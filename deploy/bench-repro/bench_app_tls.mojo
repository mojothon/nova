"""Nova benchmark harness — TLS variant.

The same harness app as :file:`bench_app.mojo` (``GET /`` → text,
``GET /health`` → JSON) served over HTTPS instead of plain HTTP, so the
two can be compared on one host under one load generator.

Why this file exists: every published Nova throughput figure was taken on
the plain-HTTP path. ``serve_tls`` is a serial accept loop (one connection
at a time), so the TLS path was never measured — the README said so in as
many words. This harness is what turns "never measured" into a number.

Modes (mutually exclusive, same as the plain variant):

1. ``--worker``    → Worker mode (spawned by master).
2. ``--workers N`` → Master mode (spawn N workers, SO_REUSEPORT).
3. no flag         → Single-process legacy mode.

Note: ``Nova.run(ssl_certfile=...)`` rejects ``graceful_shutdown_ms > 0``
(the graceful watchdog only exists on the plain-HTTP path), so the TLS
mode here deliberately passes no shutdown window.
"""

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text, json
from nova.worker import (
    is_worker_mode,
    parse_workers_arg,
    worker_count,
    spawn_workers,
    master_monitor,
)

comptime TLS_PORT = 8443
comptime CERT_FILE = "/tmp/nova_bench_tls_cert.pem"
comptime KEY_FILE = "/tmp/nova_bench_tls_key.pem"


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
    print("Nova benchmark (TLS) - mode:", mode)
    print("Listening on https://" + host + ":" + String(port))


def main() raises:
    # ── Worker mode ────────────────────────────────────────────
    if is_worker_mode():
        var wapp = _build_app()
        _print_banner("127.0.0.1", TLS_PORT, "Worker")
        wapp.run(
            host="127.0.0.1",
            port=TLS_PORT,
            ssl_certfile=CERT_FILE,
            ssl_keyfile=KEY_FILE,
            reuse_port=True,
        )
        return

    # ── Master mode: --workers N ───────────────────────────────
    var workers_arg = parse_workers_arg()
    if workers_arg > 0:
        var num = worker_count(workers_arg)
        print("Nova benchmark (TLS): [Master] Starting with", num, "workers")
        var workers = spawn_workers(num)
        master_monitor(workers)
        return

    # ── Single-process legacy mode ─────────────────────────────
    var app = _build_app()
    _print_banner("127.0.0.1", TLS_PORT, "Single-Process")
    app.run(
        host="127.0.0.1",
        port=TLS_PORT,
        ssl_certfile=CERT_FILE,
        ssl_keyfile=KEY_FILE,
        reuse_port=True,
    )
    print("Nova benchmark (TLS): server stopped.")
