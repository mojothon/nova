# ── graceful unit: serve_graceful rejects an invalid drain budget ────
# Validates the documented contract — ``timeout_ms <= 0`` must raise
# *before* any socket is bound — without starting a server.
#
# It mirrors the handler-construction sequence Nova.run() uses
# (src/nova/app.mojo), so this exercises the real public path:
#   Nova() -> NovaAppHandler -> SharedNovaHandler -> serve_graceful
# with a zero drain budget and asserts the early error.
#
# Run: pixi run mojo run -I src tests/test_graceful_unit.mojo

from std.collections import Optional
from std.memory import ArcPointer
from std.python import Python

from nova.app import Nova
from nova.assembly.app_handler import NovaAppHandler, SharedNovaHandler
from nova.graceful import serve_graceful
from nova.testing.check import check


def _py_contains(hay: String, needle: String) raises -> Bool:
    """Python-side substring check (avoids String API drift)."""
    var res = Python.evaluate("lambda h, n: n in h")(hay, needle)
    return Int(py=Python.int(res)) == 1


def _build_shared_handler() raises -> SharedNovaHandler:
    """Same construction path as Nova.run(): take() each internal field."""
    var app = Nova()

    var router = app.router.take()
    var mws = app.middlewares.take()
    var excs = app.exception_handlers.take()
    var before = app.before_request_hooks.take()
    var after = app.after_request_hooks.take()
    var static_mounts = app.static_mounts.take()

    var max_body: Optional[Int]
    if app.max_body_size:
        max_body = Optional(app.max_body_size.take())
    else:
        max_body = Optional[Int]()

    var handler = NovaAppHandler(
        router^, mws^, excs^, before^, after^, max_body^, static_mounts^,
        app.trusted_proxies.take(),
    )
    var shared = ArcPointer[NovaAppHandler](handler^)
    return SharedNovaHandler(shared.copy())


def main() raises:
    var shared = _build_shared_handler()

    var raised = False
    var message = String("")
    try:
        serve_graceful(shared^, "127.0.0.1", 8080, False, 0)
    except e:
        raised = True
        message = String(e)

    check(raised, "serve_graceful with timeout_ms=0 must raise")
    check(
        _py_contains(message, "timeout_ms"),
        "error must name the parameter (got: " + message + ")",
    )
    print("PASS: serve_graceful(timeout_ms=0) raises early: " + message)
