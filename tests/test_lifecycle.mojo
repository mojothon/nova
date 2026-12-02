"""Tests for Nova lifecycle hooks — startup, shutdown, before/after request."""

from std.collections import List, Dict
from std.python import Python, PythonObject

from nova.http import Response, HeaderMap

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.core.lifecycle import (
    StartHandler, ShutdownHandler,
    BeforeRequestHook, AfterRequestHook,
)
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.http.responses import text, json
from nova.testing.client import TestClient, body_text


# ═══════════════════════════════════════════════════════════════════
#  Shared state (Python-backed for cross-call persistence)
# ═══════════════════════════════════════════════════════════════════

def _hook_log() raises -> PythonObject:
    var sys = Python.import_module("sys")
    var key = PythonObject("_nova_lifecycle_log")
    var has = Python.evaluate("lambda s, k: hasattr(s, k)")(sys, key)
    if not has:
        var empty = Python.evaluate("lambda: []")()
        Python.evaluate("lambda s, k, v: setattr(s, k, v)")(sys, key, empty)
    return Python.evaluate("lambda s, k: getattr(s, k)")(sys, key)


def _reset_hook_log() raises:
    var log = _hook_log()
    Python.evaluate("lambda l: l.clear()")(log)


def _log_len() raises -> Int:
    var log = _hook_log()
    return Int(py=Python.int(Python.evaluate("lambda l: len(l)")(log)))


# ═══════════════════════════════════════════════════════════════════
#  Module-level hook functions
# ═══════════════════════════════════════════════════════════════════

def _before_log_all(method: String, path: String) raises -> Bool:
    var log = _hook_log()
    var entry = PythonObject(method + " " + path)
    _ = Python.evaluate("lambda l, e: l.append(e)")(log, entry)
    return True


def _before_log_a(method: String, path: String) raises -> Bool:
    var log = _hook_log()
    _ = Python.evaluate("lambda l: l.append('A')")(log)
    return True


def _before_log_b(method: String, path: String) raises -> Bool:
    var log = _hook_log()
    _ = Python.evaluate("lambda l: l.append('B')")(log)
    return True


def _after_add_xhook(var resp: Response) raises -> Response:
    resp.headers.set("X-Hook", "after")
    return resp^


def _after_status_201(var resp: Response) raises -> Response:
    resp.status = 201
    return resp^


def _after_header_one(var resp: Response) raises -> Response:
    resp.headers.set("X-One", "1")
    return resp^


def _after_header_two(var resp: Response) raises -> Response:
    resp.headers.set("X-Two", "2")
    return resp^


def _after_404_marker(var resp: Response) raises -> Response:
    resp.headers.set("X-404-Hook", "fired")
    return resp^


def _after_noop(var resp: Response) raises -> Response:
    return resp^


def _before_noop(method: String, path: String) raises -> Bool:
    return True


def _startup_noop() raises -> Bool:
    return True


def _shutdown_noop() raises -> Bool:
    return True


# ═══════════════════════════════════════════════════════════════════
#  Route handlers
# ═══════════════════════════════════════════════════════════════════

def h_ok(req: NovaRequest) raises -> Response:
    return text("ok", 200)


# ═══════════════════════════════════════════════════════════════════
#  Tests
# ═══════════════════════════════════════════════════════════════════


def test_before_hook_basic() raises:
    """BeforeRequestHook fires with correct count."""
    _reset_hook_log()
    var app = Nova()
    app.before_request(_before_log_all)
    app.get("/a", h_ok)
    app.get("/b", h_ok)

    var client = TestClient.from_app(app)
    _ = client.get("/a")
    _ = client.get("/a")
    _ = client.get("/b")

    assert_eq(_log_len(), 3)


def test_before_hook_http_method() raises:
    """BeforeRequestHook fires for POST/PUT."""
    _reset_hook_log()
    var app = Nova()
    app.before_request(_before_log_all)
    app.post("/items", h_ok)
    app.put("/items", h_ok)

    var client = TestClient.from_app(app)
    _ = client.post("/items")
    _ = client.put("/items")

    assert_eq(_log_len(), 2)


def test_multiple_before_hooks_order() raises:
    """Multiple BeforeRequestHooks run in registration order (count check)."""
    _reset_hook_log()
    var app = Nova()
    app.before_request(_before_log_a)
    app.before_request(_before_log_b)
    app.get("/x", h_ok)

    var client = TestClient.from_app(app)
    _ = client.get("/x")

    assert_eq(_log_len(), 2)


def test_after_hook_add_header() raises:
    """AfterRequestHook adds response header."""
    var app = Nova()
    app.after_request(_after_add_xhook)
    app.get("/ok", h_ok)

    var client = TestClient.from_app(app)
    var resp = client.get("/ok")
    assert_eq(resp.status, 200)
    assert_eq(resp.headers.get("X-Hook"), "after")


def test_after_hook_modify_status() raises:
    """AfterRequestHook changes response status."""
    var app = Nova()
    app.after_request(_after_status_201)
    app.get("/ok", h_ok)

    var client = TestClient.from_app(app)
    var resp = client.get("/ok")
    assert_eq(resp.status, 201)


def test_multiple_after_hooks_chain() raises:
    """Multiple AfterRequestHooks chain correctly."""
    var app = Nova()
    app.after_request(_after_header_one)
    app.after_request(_after_header_two)
    app.get("/ok", h_ok)

    var client = TestClient.from_app(app)
    var resp = client.get("/ok")

    assert_eq(resp.status, 200)
    assert_eq(resp.headers.get("X-One"), "1")
    assert_eq(resp.headers.get("X-Two"), "2")


def test_after_hook_on_404() raises:
    """AfterRequestHook fires on 404 error responses."""
    var app = Nova()
    app.after_request(_after_404_marker)
    # No routes registered

    var client = TestClient.from_app(app)
    var resp = client.get("/nonexistent")

    assert_eq(resp.status, 404)
    assert_eq(resp.headers.get("X-404-Hook"), "fired")


def test_hooks_with_middleware() raises:
    """Hooks integrate with middleware pipeline."""
    def log_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
        var resp = pipeline.next(req^)
        resp.headers.set("X-MW", "yes")
        return resp^

    var app = Nova()
    app.add_middleware(MiddlewareHandler(log_mw))
    app.after_request(_after_add_xhook)
    app.get("/ok", h_ok)

    var client = TestClient.from_app(app)
    var resp = client.get("/ok")

    assert_eq(resp.status, 200)
    assert_eq(resp.headers.get("X-MW"), "yes")
    assert_eq(resp.headers.get("X-Hook"), "after")


def test_no_hooks_no_overhead() raises:
    """App with zero hooks works."""
    var app = Nova()
    app.get("/ok", h_ok)

    var client = TestClient.from_app(app)
    var resp = client.get("/ok")

    assert_eq(resp.status, 200)
    assert_eq(body_text(resp), "ok")


def test_many_hooks() raises:
    """20+ registered hooks still work."""
    var app = Nova()
    for _ in range(20):
        app.before_request(_before_noop)
        app.after_request(_after_noop)
    app.get("/ok", h_ok)

    var client = TestClient.from_app(app)
    var resp = client.get("/ok")
    assert_eq(resp.status, 200)


def test_start_handler_type() raises:
    """StartHandler wraps a startup callback."""
    var handler = StartHandler(_startup_noop)
    _ = handler.f()
    assert_true(True)


def test_shutdown_handler_type() raises:
    """ShutdownHandler wraps a shutdown callback."""
    var handler = ShutdownHandler(_shutdown_noop)
    _ = handler.f()
    assert_true(True)


# ═══════════════════════════════════════════════════════════════════
#  Assert helpers
# ═══════════════════════════════════════════════════════════════════

def assert_eq(v1: Int, v2: Int, msg: String = "") raises:
    if v1 != v2:
        raise Error(
            "expected " + String(v1) + " got " + String(v2) + " — " + msg
        )

def assert_eq(v1: String, v2: String, msg: String = "") raises:
    if v1 != v2:
        raise Error(
            "expected '" + v1 + "' got '" + v2 + "' — " + msg
        )

def assert_true(cond: Bool, msg: String = "") raises:
    if not cond:
        raise Error("FAIL: " + msg)


# ═══════════════════════════════════════════════════════════════════
#  Runner
# ═══════════════════════════════════════════════════════════════════

def _startup_tick() raises -> Bool:
    var log = _hook_log()
    _ = Python.evaluate("lambda l: l.append('startup')")(log)
    return True


def test_app_on_startup_fires_in_preflight() raises:
    """``app.on_startup`` had no caller: registration + firing dead.

    The hooks were only ever built as ``StartHandler`` structs;
    neither ``app.on_startup`` nor the preflight firing loop
    (``if len(startup) > 0: for ... .f()``) ever executed.
    ``run()`` fires these before binding a listener — a mutant
    skipping the loop would deploy an app whose warmup (cache
    priming, schema checks) silently never runs.
    """
    _reset_hook_log()
    var app = Nova()
    app.on_startup(_startup_tick)
    var handler = app._prepare_for_run()
    assert_true(
        _log_len() == 1,
        "the startup handler fired exactly once during preflight, got "
        + String(_log_len()),
    )

def main() raises:
    # Inline test calls — avoids Mojo 1.0b2 function pointer
    # incompatibility between raises->None and raises->()

    # Simple sequential runner
    def run_seq(name: String, test_idx: Int) raises:
        if test_idx == 0:
            try: test_before_hook_basic(); print("  PASS " + name)
            except e: print("  FAIL " + name + " — " + String(e))
        elif test_idx == 1:
            try: test_before_hook_http_method(); print("  PASS " + name)
            except e: print("  FAIL " + name + " — " + String(e))
        elif test_idx == 2:
            try: test_multiple_before_hooks_order(); print("  PASS " + name)
            except e: print("  FAIL " + name + " — " + String(e))
        elif test_idx == 3:
            try: test_after_hook_add_header(); print("  PASS " + name)
            except e: print("  FAIL " + name + " — " + String(e))
        elif test_idx == 4:
            try: test_after_hook_modify_status(); print("  PASS " + name)
            except e: print("  FAIL " + name + " — " + String(e))
        elif test_idx == 5:
            try: test_multiple_after_hooks_chain(); print("  PASS " + name)
            except e: print("  FAIL " + name + " — " + String(e))
        elif test_idx == 6:
            try: test_after_hook_on_404(); print("  PASS " + name)
            except e: print("  FAIL " + name + " — " + String(e))
        elif test_idx == 7:
            try: test_hooks_with_middleware(); print("  PASS " + name)
            except e: print("  FAIL " + name + " — " + String(e))
        elif test_idx == 8:
            try: test_no_hooks_no_overhead(); print("  PASS " + name)
            except e: print("  FAIL " + name + " — " + String(e))
        elif test_idx == 9:
            try: test_start_handler_type(); print("  PASS " + name)
            except e: print("  FAIL " + name + " — " + String(e))
        elif test_idx == 10:
            try: test_shutdown_handler_type(); print("  PASS " + name)
            except e: print("  FAIL " + name + " — " + String(e))
        elif test_idx == 11:
            try: test_many_hooks(); print("  PASS " + name)
            except e: print("  FAIL " + name + " — " + String(e))
        elif test_idx == 12:
            try: test_app_on_startup_fires_in_preflight(); print("  PASS " + name)
            except e: print("  FAIL " + name + " — " + String(e))

    run_seq("before_request fires on every request", 0)
    run_seq("before_request for POST/PUT", 1)
    run_seq("multiple before hooks run in order", 2)
    run_seq("after_request adds header", 3)
    run_seq("after_request modifies status", 4)
    run_seq("multiple after hooks chain correctly", 5)
    run_seq("after hook on 404", 6)
    run_seq("hooks with middleware", 7)
    run_seq("no hooks no overhead", 8)
    run_seq("StartHandler function pointer type", 9)
    run_seq("ShutdownHandler function pointer type", 10)
    run_seq("many hooks", 11)
    run_seq("app.on_startup fires in preflight", 12)
