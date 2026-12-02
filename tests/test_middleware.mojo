"""Unit tests for Nova Middleware Pipeline (Onion Model).

Validates:
- Noop middleware passes through to the core handler
- Middleware can modify response after calling pipeline.next()
- Short-circuit / abort (not calling pipeline.next) works
- Exception from handler bubbles through pipeline
- Middleware can catch and transform handler exceptions
- Empty middleware chain reaches handler directly
- Multiple middleware layers execute in registration order
"""

from std.collections import List, Dict
from nova.http import Request, Response
from nova.core.request import NovaRequest
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.middlewares.configs import MetricsConfig, middleware_config_metrics


# ═══════════════════════════════════════════════════════════════════════
# Helpers
# ═══════════════════════════════════════════════════════════════════════

def _bytes(s: String) raises -> List[UInt8]:
    var out = List[UInt8](capacity=s.byte_length())
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        out.append(p.unsafe_offset(i)[])
    return out^


def _body_str(resp: Response) raises -> String:
    var s = String(capacity_bytes=len(resp.body) + 1)
    for b in resp.body:
        s += chr(Int(b))
    return s^


def _text_response(body: String) raises -> Response:
    var b = _bytes(body)
    var resp = Response(status=200, body=b^)
    resp.headers.set("Content-Type", "text/plain; charset=utf-8")
    return resp^


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def assert_false(condition: Bool, msg: String = "") raises:
    if condition:
        var detail = msg if msg != "" else "assertion failed (expected false)"
        raise Error(detail)


# ═══════════════════════════════════════════════════════════════════════
# Core handlers (the innermost layer of the onion)
# ═══════════════════════════════════════════════════════════════════════

def _core_ok(req: NovaRequest) raises -> Response:
    return _text_response("core")


def _core_crash(req: NovaRequest) raises -> Response:
    raise Error("boom from handler")


# ═══════════════════════════════════════════════════════════════════════
# Middleware functions (module-level for function pointer compatibility)
# ═══════════════════════════════════════════════════════════════════════

def _mw_noop(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Pass through — does nothing, just calls next."""
    return pipeline.next(req^)


def _mw_add_header(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Modify response after calling next: adds X-Test header."""
    var resp = pipeline.next(req^)
    resp.headers.set("X-Test", "modified")
    return resp^


def _mw_abort_403(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Short-circuit: return 403 without calling pipeline.next()."""
    var body = _bytes("forbidden by middleware")
    var resp = Response(status=403, body=body^)
    resp.headers.set("Content-Type", "text/plain; charset=utf-8")
    return resp^


def _mw_catch_exception(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Catch exception from downstream and return 500."""
    try:
        return pipeline.next(req^)
    except e:
        var body = _bytes("caught: " + String(e))
        var resp = Response(status=500, body=body^)
        return resp^


def _mw_let_exception_pass(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Do NOT catch — let exception bubble through."""
    return pipeline.next(req^)


def _mw_outer_keeps_cfg(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Read my own config on the way in, stamp it on the way out."""
    var mine = pipeline.cfg().value()[].metrics.exclude_path
    var resp = pipeline.next(req^)
    resp.headers.set("X-Outer-Exclude", mine)
    return resp^


def _mw_inner_keeps_cfg(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Same, one layer in — the two must not answer for each other."""
    var mine = pipeline.cfg().value()[].metrics.exclude_path
    var resp = pipeline.next(req^)
    resp.headers.set("X-Inner-Exclude", mine)
    return resp^


# ═══════════════════════════════════════════════════════════════════════
# Test: the pipeline reports *which* middleware is running
# ═══════════════════════════════════════════════════════════════════════


def test_pipeline_reports_each_middleware_config() raises:
    """Each middleware reads its own config, not the last one installed.

    The pipeline reports whose body is running by cursor, so the config has to
    be taken on the way in — before ``next()`` moves that cursor. This used to
    assert it with a key string; the middleware now stamps a value it could
    only have read from its own config, which fails for the same reason but
    exercises the path middleware actually take.
    """
    var mw_list = List[MiddlewareHandler]()
    mw_list.append(
        MiddlewareHandler(
            _mw_outer_keeps_cfg,
            middleware_config_metrics(MetricsConfig("/outer")),
        )
    )
    mw_list.append(
        MiddlewareHandler(
            _mw_inner_keeps_cfg,
            middleware_config_metrics(MetricsConfig("/inner")),
        )
    )
    var pipeline = Pipeline(mw_list^, _core_ok)

    var flare_req = Request(method="GET", url="/test")
    var params = Dict[String, String]()
    var nova_req = NovaRequest(flare_req, params^)
    var resp = pipeline.next(nova_req^)

    assert_true(
        String(resp.headers.get("X-Outer-Exclude")) == "/outer",
        "outer reads its own config, got '"
        + String(resp.headers.get("X-Outer-Exclude")) + "'",
    )
    assert_true(
        String(resp.headers.get("X-Inner-Exclude")) == "/inner",
        "inner reads its own config, got '"
        + String(resp.headers.get("X-Inner-Exclude")) + "'",
    )

    # A middleware installed without config sees the empty carrier, not a
    # neighbour's.
    var plain = List[MiddlewareHandler]()
    plain.append(MiddlewareHandler(_mw_inner_keeps_cfg))
    var plain_pipeline = Pipeline(plain^, _core_ok)
    var flare_req2 = Request(method="GET", url="/test")
    var params2 = Dict[String, String]()
    var nova_req2 = NovaRequest(flare_req2, params2^)
    var resp2 = plain_pipeline.next(nova_req2^)

    assert_true(
        String(resp2.headers.get("X-Inner-Exclude")) == "/metrics",
        "a middleware installed without config sees the default",
    )


# ═══════════════════════════════════════════════════════════════════════
# Test 1: Noop middleware passes through to core handler
# ═══════════════════════════════════════════════════════════════════════

def test_noop_middleware() raises:
    var mw_list = List[MiddlewareHandler]()
    mw_list.append(MiddlewareHandler(_mw_noop))
    var pipeline = Pipeline(mw_list^, _core_ok)

    var flare_req = Request(method="GET", url="/test")
    var params = Dict[String, String]()
    var nova_req = NovaRequest(flare_req, params^)
    var resp = pipeline.next(nova_req^)

    assert_true(resp.status == 200, "expected 200, got " + String(resp.status))
    assert_true(_body_str(resp) == "core", "noop should pass through to core handler")


# ═══════════════════════════════════════════════════════════════════════
# Test 2: Middleware can modify response (post-processing)
# ═══════════════════════════════════════════════════════════════════════

def test_middleware_modifies_response() raises:
    var mw_list = List[MiddlewareHandler]()
    mw_list.append(MiddlewareHandler(_mw_add_header))
    var pipeline = Pipeline(mw_list^, _core_ok)

    var flare_req = Request(method="GET", url="/test")
    var params = Dict[String, String]()
    var nova_req = NovaRequest(flare_req, params^)
    var resp = pipeline.next(nova_req^)

    assert_true(resp.status == 200)
    var xtest = resp.headers.get("X-Test")
    assert_true(xtest == "modified", "middleware should add X-Test header, got: " + xtest)


# ═══════════════════════════════════════════════════════════════════════
# Test 3: Middleware short-circuit — abort without calling next()
# ═══════════════════════════════════════════════════════════════════════

def test_middleware_abort() raises:
    var mw_list = List[MiddlewareHandler]()
    mw_list.append(MiddlewareHandler(_mw_abort_403))
    var pipeline = Pipeline(mw_list^, _core_ok)

    var flare_req = Request(method="GET", url="/blocked")
    var params = Dict[String, String]()
    var nova_req = NovaRequest(flare_req, params^)
    var resp = pipeline.next(nova_req^)

    assert_true(resp.status == 403, "abort middleware should return 403")
    assert_true(_body_str(resp) == "forbidden by middleware",
                "should return middleware-generated body")


# ═══════════════════════════════════════════════════════════════════════
# Test 4: Exception from handler bubbles through uncaught middleware
# ═══════════════════════════════════════════════════════════════════════

def test_exception_bubbles() raises:
    var mw_list = List[MiddlewareHandler]()
    mw_list.append(MiddlewareHandler(_mw_let_exception_pass))
    var pipeline = Pipeline(mw_list^, _core_crash)

    var flare_req = Request(method="GET", url="/crash")
    var params = Dict[String, String]()
    var nova_req = NovaRequest(flare_req, params^)

    var caught = False
    try:
        _ = pipeline.next(nova_req^)
    except e:
        caught = True
    assert_true(caught, "exception from handler should bubble through middleware")


# ═══════════════════════════════════════════════════════════════════════
# Test 5: Middleware catches handler exception and returns 500
# ═══════════════════════════════════════════════════════════════════════

def test_exception_caught() raises:
    var mw_list = List[MiddlewareHandler]()
    mw_list.append(MiddlewareHandler(_mw_catch_exception))
    var pipeline = Pipeline(mw_list^, _core_crash)

    var flare_req = Request(method="GET", url="/crash")
    var params = Dict[String, String]()
    var nova_req = NovaRequest(flare_req, params^)
    var resp = pipeline.next(nova_req^)

    assert_true(resp.status == 500, "catching middleware should return 500")
    assert_true("caught:" in _body_str(resp),
                "body should contain caught exception message, got: " + _body_str(resp))


# ═══════════════════════════════════════════════════════════════════════
# Test 6: Empty middleware chain reaches handler directly
# ═══════════════════════════════════════════════════════════════════════

def test_empty_middleware_chain() raises:
    var mw_list = List[MiddlewareHandler]()
    var pipeline = Pipeline(mw_list^, _core_ok)

    var flare_req = Request(method="GET", url="/test")
    var params = Dict[String, String]()
    var nova_req = NovaRequest(flare_req, params^)
    var resp = pipeline.next(nova_req^)

    assert_true(resp.status == 200)
    assert_true(_body_str(resp) == "core", "empty chain should reach handler directly")


# ═══════════════════════════════════════════════════════════════════════
# Test 7: Multiple middleware layers execute
# ═══════════════════════════════════════════════════════════════════════

def test_multi_middleware() raises:
    """Multiple middlewares: both AddHeader and Noop wrapping core.
    AddHeader is outermost → response should have X-Test header."""
    var mw_list = List[MiddlewareHandler]()
    mw_list.append(MiddlewareHandler(_mw_add_header))
    mw_list.append(MiddlewareHandler(_mw_noop))
    var pipeline = Pipeline(mw_list^, _core_ok)

    var flare_req = Request(method="GET", url="/test")
    var params = Dict[String, String]()
    var nova_req = NovaRequest(flare_req, params^)
    var resp = pipeline.next(nova_req^)

    assert_true(resp.status == 200)
    assert_true(_body_str(resp) == "core", "multi-mw should reach handler")
    assert_true(resp.headers.get("X-Test") == "modified",
                "outer middleware should add X-Test header")


# ═══════════════════════════════════════════════════════════════════════
# Test 8: Abort middleware before other middleware skips inner layers
# ═══════════════════════════════════════════════════════════════════════

def test_abort_skips_inner() raises:
    """Abort middleware is first → X-Test middleware and handler are both skipped."""
    var mw_list = List[MiddlewareHandler]()
    mw_list.append(MiddlewareHandler(_mw_abort_403))
    mw_list.append(MiddlewareHandler(_mw_add_header))
    var pipeline = Pipeline(mw_list^, _core_ok)

    var flare_req = Request(method="GET", url="/blocked")
    var params = Dict[String, String]()
    var nova_req = NovaRequest(flare_req, params^)
    var resp = pipeline.next(nova_req^)

    assert_true(resp.status == 403)
    # X-Test header should NOT be present (AddHeader middleware was skipped)
    var xtest = resp.headers.get("X-Test")
    assert_true(xtest == "", "inner middleware should be skipped, X-Test should be empty")


# ═══════════════════════════════════════════════════════════════════════
# Runner
# ═══════════════════════════════════════════════════════════════════════

def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_noop_middleware")
    tests.append("test_middleware_modifies_response")
    tests.append("test_middleware_abort")
    tests.append("test_exception_bubbles")
    tests.append("test_exception_caught")
    tests.append("test_empty_middleware_chain")
    tests.append("test_multi_middleware")
    tests.append("test_abort_skips_inner")
    tests.append("test_pipeline_reports_each_middleware_config")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_noop_middleware":
                test_noop_middleware()
            elif name == "test_middleware_modifies_response":
                test_middleware_modifies_response()
            elif name == "test_middleware_abort":
                test_middleware_abort()
            elif name == "test_exception_bubbles":
                test_exception_bubbles()
            elif name == "test_exception_caught":
                test_exception_caught()
            elif name == "test_empty_middleware_chain":
                test_empty_middleware_chain()
            elif name == "test_multi_middleware":
                test_multi_middleware()
            elif name == "test_abort_skips_inner":
                test_abort_skips_inner()
            elif name == "test_pipeline_reports_each_middleware_config":
                test_pipeline_reports_each_middleware_config()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
