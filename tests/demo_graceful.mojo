"""Minimal end-to-end demo for graceful shutdown drain verification.

Slow 3s handler: send a request, SIGTERM mid-flight, and confirm the
in-flight request still completes (drain) and the process exits cleanly.
"""
from std.ffi import c_int, external_call

from nova import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text


def _health(req: NovaRequest) raises -> Response:
    return text("ok", 200)


def _slow(req: NovaRequest) raises -> Response:
    _ = external_call["usleep", c_int, c_int](c_int(3_000_000))
    return text("ok", 200)


def main() raises:
    var app = Nova()
    app.get("/health", _health)
    app.get("/", _slow)
    print("demo_graceful: serving on 18080")
    app.run(
        host="127.0.0.1",
        port=18080,
        reuse_port=False,
        graceful_shutdown_ms=10_000,
    )
    print("demo_graceful: server exited cleanly")
