"""TLS dispatch benchmark server: three lanes, one binary.

Answers ``/hit`` over HTTPS, wired three ways so the *dispatch* is the
only difference between runs — same route shape, same response body:

* ``serial``  — ordinary route, serial accept loop (the pre-3.3.0 shape);
* ``python``  — ordinary route off the loop: connection threads take the
  GIL and the accept loop gives it up (``ssl_concurrent_python=True``);
* ``raw``     — raw route off the loop (3.3.0), no GIL involved at all.

Pick one with ``BENCH_MODE``. Because the body is identical in all
three, a QPS difference between them is the dispatch, not the work.

This file is only the server; ``scripts/bench_tls_lane.sh`` drives it
with wrk. Kept in the repo so the numbers in ``docs/benchmarks.md`` can
be re-collected rather than taken on trust.

Usage::

    BENCH_MODE=python pixi run mojo run -I src scripts/bench_tls_lane.mojo
"""

from std.python import Python

from flare.http import Request, Response
from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http.responses import text

comptime PORT: Int = 18451
"""Bench port (off the ranges used by the test suites)."""

comptime CERT = "/tmp/nova_tls_cert.pem"
"""Self-signed cert; the driver generates it if missing."""

comptime KEY = "/tmp/nova_tls_key.pem"
"""Matching key."""


def _raw(req: Request) raises -> Response:
    """Raw route: pure Mojo, no NovaRequest, no DI scope."""
    return text("ok")


def _plain(req: NovaRequest) raises -> Response:
    """Ordinary route: NovaRequest + DI scope, i.e. it reaches Python."""
    return text("ok")


def main() raises:
    var env = Python.evaluate(
        "lambda: __import__('os').environ.get('BENCH_MODE', 'serial')"
    )
    var mode = String(env())
    var app = Nova()
    if mode == "raw":
        app.raw_get("/hit", _raw)
        app.run(
            host="127.0.0.1",
            port=PORT,
            ssl_certfile=CERT,
            ssl_keyfile=KEY,
            ssl_concurrent=True,
        )
    elif mode == "python":
        app.get("/hit", _plain)
        app.run(
            host="127.0.0.1",
            port=PORT,
            ssl_certfile=CERT,
            ssl_keyfile=KEY,
            ssl_concurrent=True,
            ssl_concurrent_python=True,
        )
    else:
        app.get("/hit", _plain)
        app.run(
            host="127.0.0.1",
            port=PORT,
            ssl_certfile=CERT,
            ssl_keyfile=KEY,
            ssl_concurrent=False,
        )
