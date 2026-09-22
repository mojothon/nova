"""Python-free request lanes: only what Nova can *prove* is pure Mojo.

``NovaAppHandler.python_free`` answers one question the HTTP/3 reactor
asks per request — "must I hold the GIL for this one?"  Getting it
wrong is not a bug anyone can catch: the H3 reactor runs on a raw
pthread with no Python thread state, so a false "yes" is a segfault
inside CPython rather than an exception you could convert into a 500.
The predicate is therefore conservative by design, and this file pins
down both directions of that caution:

- an app made only of raw routes is Python-free, its 404 path included;
- anything else rolls back to "Python-bound" — except the requests that
  land on a raw route, which bypass ``NovaRequest``, middleware, DI and
  hooks entirely and so are pure whatever else the app registered;
- and except an ordinary route that *declared* itself pure
  (``app.get(..., python_free=True)``): Nova cannot prove anything about
  an arbitrary closure, so the promise has to come from the author, and
  it is void the moment a hook or middleware stands in the way.

The last case is the tripwire tying the predicate back to reality: what
``python_free`` calls pure must be exactly what ``serve`` dispatches to
the raw lane.  If someone later makes routing smarter (or dumber)
without touching the predicate, these two drift apart here, on purpose.

Fidelity note: hosting ``/openapi.json`` + ``/docs`` costs Python — two
ordinary routes, and a document snapshot kept in a dict — which is why
``run()`` no longer mounts them on its own (V2-04).  Case 1 exists
because ``build_handler()`` never did either; the two cases at the end
bracket the change: the default served app stays pure, asking for the
docs puts it back on the Python-bound side.

Run: pixi run mojo run -I src tests/test_python_free_lane.mojo
"""

from std.collections import List

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Request, Response, text
from nova.testing.check import check


def _raw(req: Request) raises -> Response:
    """Raw route handler — what every raw route promises to be."""
    return text("raw")


def _nova(req: NovaRequest) raises -> Response:
    """Ordinary Nova handler: NovaRequest, middleware chain, hooks."""
    return text("nova")


def _error_handler(
    method: String, path: String, status: Int, detail: String
) raises -> Response:
    """Exception handler — arbitrary user code, so Python-bound."""
    return text(detail)


def _allow(method: String, url: String) raises -> Bool:
    """Hook that lets everything through (its body is not the point)."""
    return True


def _body_string(resp: Response) raises -> String:
    """Concatenate response bytes into text."""
    var s = String("")
    for b in resp.body:
        s += chr(Int(b))
    return s^


# ── Cases ─────────────────────────────────────────────────────────


def case_raw_only_app_is_python_free() raises:
    """Raw routes bind no Python: not the route, not even its misses."""
    var app = Nova()
    app.raw_get("/heavy", _raw)
    var handler = app.build_handler()

    check(
        not handler.serves_python(),
        "an app of nothing but raw routes never binds Python",
    )
    check(
        handler.python_free("GET", "/heavy"),
        "so its raw route is served without touching Python",
    )
    check(
        handler.python_free("GET", "/missing"),
        "and so is its 404 — the built-in error response is pure Mojo",
    )


def case_an_ordinary_route_binds_python() raises:
    """One ordinary route is enough to lose the guarantee."""
    var app = Nova()
    app.get("/hi", _nova)
    var handler = app.build_handler()

    check(
        handler.serves_python(),
        "a Nova handler is arbitrary code: assume it may reach Python",
    )
    check(
        not handler.python_free("GET", "/hi"),
        "so the app-level route answers Python-bound",
    )
    check(
        not handler.python_free("GET", "/missing"),
        "and so does everything else once anything can reach Python",
    )


def case_a_raw_route_stays_free_inside_a_bound_app() raises:
    """Purity is per request: a raw hit stays free even among others."""
    var app = Nova()
    app.get("/hi", _nova)
    app.raw_get("/heavy", _raw)
    var handler = app.build_handler()

    check(handler.serves_python(), "the app as a whole binds Python")
    check(
        handler.python_free("GET", "/heavy"),
        "but this request goes nowhere near NovaRequest or the chain",
    )
    check(
        handler.python_free("GET", "/heavy?depth=3"),
        "the query string is not part of the raw table key",
    )
    check(
        not handler.python_free("POST", "/heavy"),
        "the method is part of it, though — a miss falls through",
    )
    check(
        not handler.python_free("GET", "/hi"),
        "and the ordinary route stays Python-bound",
    )


def case_hooks_and_handlers_rollback_the_app_flag() raises:
    """Hooks and exception handlers make the *app* Python-bound.

    A raw hit is unaffected: it never reaches them.
    """
    var app = Nova()
    app.raw_get("/heavy", _raw)
    app.before_request(_allow)
    app.add_exception_handler(500, _error_handler)
    var handler = app.build_handler()

    check(
        handler.serves_python(),
        "a hook and an exception handler are arbitrary closures",
    )
    check(
        handler.python_free("GET", "/heavy"),
        "the raw lane skips hooks, middleware and handlers alike",
    )
    check(
        not handler.python_free("GET", "/missing"),
        "but a miss runs the hook and the 500 handler — Python-bound",
    )


def case_the_predicate_matches_what_serve_actually_runs() raises:
    """``python_free`` must agree with the lane ``serve`` dispatches to.

    The whole point is that the reactor trusts this answer before doing
    anything else, so it is not allowed to describe the request module
    differently from how the dispatcher will treat it.
    """
    var app = Nova()
    app.get("/hi", _nova)
    app.raw_get("/heavy", _raw)
    var handler = app.build_handler()

    var raw_resp = handler.serve(Request("GET", "/heavy", List[UInt8]()))
    check(
        handler.python_free("GET", "/heavy"),
        "a raw route still answers Python-free once the app is bound",
    )
    check(
        _body_string(raw_resp) == "raw",
        "and the Python-free answer points at the lane that served it",
    )
    var nova_resp = handler.serve(Request("GET", "/hi", List[UInt8]()))
    check(
        not handler.python_free("GET", "/hi"),
        "an ordinary route answers Python-bound",
    )
    check(
        _body_string(nova_resp) == "nova",
        "and really did go through the NovaRequest path",
    )
    var miss = handler.serve(Request("GET", "/missing", List[UInt8]()))
    check(
        not handler.python_free("GET", "/missing") and miss.status == 404,
        "misses included: 404 arrives from the ordinary path",
    )


def case_the_default_served_app_stays_python_free() raises:
    """Nothing is mounted unless asked: run()'s pre-flight stays pure.

    ``run()`` used to add two ordinary routes of its own accord, and one
    ordinary route is enough to lose the whole guarantee — so every
    served app was Python-bound whether it wanted the docs or not.
    """
    var app = Nova()
    app.raw_get("/heavy", _raw)
    var handler = app._prepare_for_run()

    check(
        not handler.serves_python(),
        "run() adds no route this app did not register",
    )
    check(
        handler.python_free("GET", "/heavy"),
        "so the raw lane survives the path run() actually serves on",
    )


def case_asking_for_the_docs_costs_python_again() raises:
    """The opt-in is honest about its price: two ordinary routes."""
    var app = Nova()
    app.raw_get("/heavy", _raw)
    app.enable_openapi_docs()
    var handler = app._prepare_for_run()

    check(
        handler.serves_python(),
        "docs handlers are ordinary resources — purity is gone again",
    )
    check(
        handler.serve(Request("GET", "/docs", List[UInt8]())).status == 200,
        "and the page is really there: you get what you opted into",
    )


def case_a_declared_route_is_python_free() raises:
    """Purity can be declared: ``app.get(..., python_free=True)``.

    Nova cannot look inside a closure, so an ordinary route counts as
    Python-bound by default — the only way to know what it does is to
    ask whoever wrote it. Declaring it is that answer, and it is the
    same kind of contract a raw route already rides on.
    """
    var app = Nova()
    app.get("/ping", _nova, python_free=True)
    var handler = app.build_handler()

    check(
        not handler.serves_python(),
        "every ordinary route declared itself pure, so the app is not "
        "Python-bound",
    )
    check(
        handler.python_free("GET", "/ping"),
        "and that route is served without holding the GIL",
    )
    check(
        handler.python_free("GET", "/missing"),
        "its 404 included — nothing in the app bound Python",
    )
    check(
        _body_string(handler.serve(Request("GET", "/ping", List[UInt8]())))
        == "nova",
        "and the answer still points at the lane that served it",
    )


def case_one_undeclared_route_keeps_the_app_bound() raises:
    """The promise is per route: one silent route is enough to lose it.

    ``serves_python()`` is the app-level answer, so a single route that
    made no promise puts the app back on the Python-bound side — while
    the route that did promise keeps its own answer.
    """
    var app = Nova()
    app.get("/ping", _nova, python_free=True)
    app.get("/hi", _nova)
    var handler = app.build_handler()

    check(handler.serves_python(), "one route made no promise")
    check(
        handler.python_free("GET", "/ping"),
        "the declared route is still free — the promise is per route",
    )
    check(
        not handler.python_free("GET", "/hi"),
        "the undeclared one is not: nobody promised anything about it",
    )
    check(
        not handler.python_free("GET", "/missing"),
        "and a miss falls back to Python-bound, as it must",
    )


def case_a_promise_cannot_cover_the_hooks() raises:
    """Whatever runs *before* the handler is outside the promise.

    Hooks, middleware, static mounts and exception handlers run on
    every request regardless of which route matched, so a route's
    promise cannot speak for them.
    """
    var app = Nova()
    app.get("/ping", _nova, python_free=True)
    app.before_request(_allow)
    var handler = app.build_handler()

    check(handler.serves_python(), "a hook is an arbitrary closure too")
    check(
        not handler.python_free("GET", "/ping"),
        "so the route's promise is void: this request crosses the hook",
    )


def main() raises:
    case_raw_only_app_is_python_free()
    case_an_ordinary_route_binds_python()
    case_a_raw_route_stays_free_inside_a_bound_app()
    case_hooks_and_handlers_rollback_the_app_flag()
    case_the_predicate_matches_what_serve_actually_runs()
    case_the_default_served_app_stays_python_free()
    case_asking_for_the_docs_costs_python_again()
    case_a_declared_route_is_python_free()
    case_one_undeclared_route_keeps_the_app_bound()
    case_a_promise_cannot_cover_the_hooks()
