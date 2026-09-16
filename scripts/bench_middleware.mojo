"""Nova middleware-path benchmark server.

What the middleware onion costs per request, measured end to end over a
real socket.

``/ping`` is an ordinary route (not a raw one), so every request goes through
the **default** path: ``NovaRequest`` construction, then the middleware onion.
``RequestIDMiddleware`` and a permissive ``CORSMiddleware`` are mounted, and
the driver sends an ``Origin`` header, so each request runs the full CORS
decision — wildcard matching, header stamping, ``Vary`` — rather than the
"no Origin, pass through" shortcut. That is the path worth measuring: with no
Origin header CORS returns immediately and the benchmark would say nothing.

Usage::

    pixi run mojo run -I src scripts/bench_middleware.mojo
    scripts/bench_middleware.sh
"""

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response, text
from nova.middlewares import CORSMiddleware, RequestIDMiddleware


comptime PORT: Int = 8098
"""Bench port (off the ranges used by the test suites)."""


def ping(req: NovaRequest) raises -> Response:
    """Fast endpoint answered by the ordinary route path."""
    return text("ok")


def _build_app() raises -> Nova:
    var app = Nova()
    var rid = RequestIDMiddleware()
    var cors = CORSMiddleware.permissive()
    app.add_middleware(rid.install())
    app.add_middleware(cors.install())
    app.get("/ping", ping)
    return app^


def main() raises:
    var app = _build_app()
    app.run(host="127.0.0.1", port=PORT, reuse_port=True)
