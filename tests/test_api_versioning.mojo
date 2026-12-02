"""Tests for nova.routing.versioning — strategies, groups, version parsing."""

from nova.http import Response
from std.python import Python, PythonObject
from std.collections import List, Dict
from json.prelude import Value, loads

from nova.app import Nova
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.testing.client import TestClient, body_text
from nova.routing.versioning import (
    Strategy, VersionedGroup, VersionedRouteRecord,
    parse_version_header, extract_query_version, _version_check_fn,
)
from nova.core.request import NovaRequest


def _ok_handler(req: NovaRequest) raises -> Response:
    return Response(status=200, body=List[UInt8]())


def _created_handler(req: NovaRequest) raises -> Response:
    return Response(status=201, body=List[UInt8]())


def _no_content_handler(req: NovaRequest) raises -> Response:
    return Response(status=204, body=List[UInt8]())


def assert_true(cond: Bool, msg: String = "") raises:
    if not cond:
        raise Error("ASSERTION FAILED" + (" — " + msg if msg != "" else ""))


def assert_equal_int(a: Int, b: Int, msg: String = "") raises:
    if a != b:
        var _py_str = Python.evaluate("lambda v: str(v)")
        var s = String(_py_str(Python.int(a))) + " != " + String(_py_str(Python.int(b)))
        raise Error("ASSERTION FAILED: " + s + ((" — " + msg) if msg != "" else ""))


def assert_equal_str(a: String, b: String, msg: String = "") raises:
    if a != b:
        raise Error("ASSERTION FAILED: '" + a + "' != '" + b + "'" + ((" — " + msg) if msg != "" else ""))


# ── Tests: Strategy ────────────────────────────────────────────────────


def test_strategy_values() raises:
    assert_equal_str(Strategy.Path().value, "path")
    assert_equal_str(Strategy.Header().value, "header")
    assert_equal_str(Strategy.Query().value, "query")


def test_strategy_copy() raises:
    var s1 = Strategy.Header()
    var s2 = s1.copy()
    assert_equal_str(s1.value, s2.value)


# ── Tests: VersionedGroup.path ────────────────────────────────────────


def test_group_path_create() raises:
    var group = VersionedGroup.path("/api/v2")
    assert_equal_str(group.prefix, "/api/v2")
    assert_equal_str(group.strategy.value, "path")
    assert_equal_str(group.version, "v2")


def test_group_path_routes() raises:
    var group = VersionedGroup.path("/api/v1")
    group.get("/users", _ok_handler)
    group.post("/users", _created_handler)
    assert_equal_int(len(group.routes), 2)


def test_group_resolve_path() raises:
    var group = VersionedGroup.path("/api/v1")
    var path = group.resolve_path("/users", Strategy.Path())
    assert_equal_str(path, "/api/v1/users")


def test_group_resolve_prefix() raises:
    var group = VersionedGroup.path("/api/v2")
    var prefix = group.resolve_prefix(Strategy.Path())
    assert_equal_str(prefix, "/api/v2")


# ── Tests: VersionedGroup.header ──────────────────────────────────────


def test_group_header_create() raises:
    var group = VersionedGroup.header("/api", version="v3")
    assert_equal_str(group.strategy.value, "header")
    assert_equal_str(group.version, "v3")


def test_group_header_routes() raises:
    var group = VersionedGroup.header("/api", version="v1")
    group.get("/items", _ok_handler)
    group.delete("/items", _no_content_handler)
    group.put("/items", _ok_handler)
    group.patch("/items", _ok_handler)
    group.options("/items", _ok_handler)
    assert_equal_int(len(group.routes), 5)


def test_group_header_resolve_path() raises:
    var group = VersionedGroup.header("/api", version="v1")
    var path = group.resolve_path("/items", Strategy.Header())
    assert_equal_str(path, "/api/items")


# ── Tests: VersionedGroup.query ───────────────────────────────────────


def test_group_query_create() raises:
    var group = VersionedGroup.query("/api", version="2")
    assert_equal_str(group.strategy.value, "query")
    assert_equal_str(group.version, "2")


def test_group_query_routes() raises:
    var group = VersionedGroup.query("/api/v2", version="2")
    group.get("/posts", _ok_handler)
    assert_equal_int(len(group.routes), 1)


# ── Tests: parse_version_header ───────────────────────────────────────


def test_parse_vnd_header() raises:
    var v = parse_version_header("application/vnd.nova.v2+json")
    assert_equal_str(v, "v2")


def test_parse_vnd_header_v3() raises:
    var v = parse_version_header("application/vnd.nova.v3+json")
    assert_equal_str(v, "v3")


def test_parse_version_param() raises:
    var v = parse_version_header("application/json; version=2")
    assert_equal_str(v, "2")


def test_parse_empty_header() raises:
    var v = parse_version_header("")
    assert_equal_str(v, "")


def test_parse_unrelated_header() raises:
    var v = parse_version_header("text/html")
    assert_equal_str(v, "")


# ── Tests: extract_query_version ──────────────────────────────────────


def test_parse_vnd_without_suffix() raises:
    """A vendor MIME with no ``+json`` still yields the whole tag."""
    var v = parse_version_header("application/vnd.nova.v2")
    assert_equal_str(v, "v2")


def test_parse_version_param_with_trailing_params() raises:
    """A ``;`` after the version must not leak into the value."""
    var v = parse_version_header("application/json; version=2; q=1")
    assert_equal_str(v, "2")


def test_extract_query_version_present() raises:
    var params = Dict[String, String]()
    params["api_version"] = "2"
    var v = extract_query_version(params)
    assert_equal_str(v, "2")


def test_extract_query_version_missing() raises:
    var params = Dict[String, String]()
    params["sort"] = "asc"
    var v = extract_query_version(params)
    assert_equal_str(v, "")


def test_extract_query_version_empty_dict() raises:
    var params = Dict[String, String]()
    var v = extract_query_version(params)
    assert_equal_str(v, "")


# ── Tests: VersionedGroup.versions ────────────────────────────────────


def test_group_versions_path() raises:
    var group = VersionedGroup.path("/api/v1")
    var vs = group.versions()
    assert_equal_int(len(vs), 1)
    assert_equal_str(vs[0], "v1")


# ── Version negotiation middleware ────────────────────────────────────


def _has_key(v: Value, key: String) raises -> Bool:
    var keys = v.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def _mismatch_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Set up a version mismatch ahead of ``_version_check_fn``."""
    req.state["expected_version"] = "v2"
    req.state["api_version"] = "v1"
    return pipeline.next(req^)


def _match_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Set up matching versions ahead of ``_version_check_fn``."""
    req.state["expected_version"] = "v2"
    req.state["api_version"] = "v2"
    return pipeline.next(req^)


def test_version_check_mismatch_returns_406() raises:
    """Version mismatch → 406 whose body is an ``{"error": ...}`` envelope.

    The middleware builds this body itself and hands it straight to the
    response; nothing else in the framework reads it. Asserted against the
    *parsed* document rather than its printed form, so it survives a change
    of serializer: the shape is the contract, the whitespace is not. Both
    versions are pinned — a client reading this can only act on it if it
    can tell which side refused.
    """
    var app = Nova()
    app.add_middleware(MiddlewareHandler(_mismatch_mw))
    app.add_middleware(MiddlewareHandler(_version_check_fn))
    app.get("/ping", _ok_handler)
    var client = TestClient.from_app(app)
    var resp = client.get("/ping")
    assert_equal_int(resp.status, 406, "mismatch → 406")
    var body = body_text(resp)
    var doc = loads(body.copy())
    assert_true(doc.is_object(), "body is a JSON object: " + body)
    assert_true(_has_key(doc, "error"), "body carries an error key: " + body)
    var msg = String(doc["error"].string_value())
    assert_true(msg.find("v1") != -1, "names the version offered: " + msg)
    assert_true(msg.find("v2") != -1, "names the version expected: " + msg)


def test_version_check_match_reaches_handler() raises:
    """Matching version reaches the handler — the 406 is not sticky."""
    var app = Nova()
    app.add_middleware(MiddlewareHandler(_match_mw))
    app.add_middleware(MiddlewareHandler(_version_check_fn))
    app.get("/ping", _ok_handler)
    var client = TestClient.from_app(app)
    assert_equal_int(client.get("/ping").status, 200, "match → 200")


def test_version_check_unconfigured_passes_through() raises:
    """No ``expected_version`` → nothing to disagree about → pass through."""
    var app = Nova()
    app.add_middleware(MiddlewareHandler(_version_check_fn))
    app.get("/ping", _ok_handler)
    var client = TestClient.from_app(app)
    assert_equal_int(client.get("/ping").status, 200, "unconfigured → 200")


# ── Test runner ───────────────────────────────────────────────────────


def test_parse_header_vendor_mime() raises:
    """The vendor MIME form surfaces its version verbatim."""
    assert_equal_str(
        parse_version_header("application/vnd.nova.v2+json"), "v2",
        "vendor MIME yields v2",
    )
    assert_equal_str(
        parse_version_header("application/json; version=2"), "2",
        "parameter form yields 2",
    )
    assert_equal_str(
        parse_version_header(""), "",
        "empty Accept yields empty",
    )


def main() raises:
    test_parse_header_vendor_mime()
    var tests = List[String]()
    tests.append("test_strategy_values")
    tests.append("test_strategy_copy")
    tests.append("test_group_path_create")
    tests.append("test_group_path_routes")
    tests.append("test_group_resolve_path")
    tests.append("test_group_resolve_prefix")
    tests.append("test_group_header_create")
    tests.append("test_group_header_routes")
    tests.append("test_group_header_resolve_path")
    tests.append("test_group_query_create")
    tests.append("test_group_query_routes")
    tests.append("test_parse_vnd_header")
    tests.append("test_parse_vnd_header_v3")
    tests.append("test_parse_version_param")
    tests.append("test_parse_empty_header")
    tests.append("test_parse_unrelated_header")
    tests.append("test_parse_vnd_without_suffix")
    tests.append("test_parse_version_param_with_trailing_params")
    tests.append("test_extract_query_version_present")
    tests.append("test_extract_query_version_missing")
    tests.append("test_extract_query_version_empty_dict")
    tests.append("test_group_versions_path")
    tests.append("test_version_check_mismatch_returns_406")
    tests.append("test_version_check_match_reaches_handler")
    tests.append("test_version_check_unconfigured_passes_through")

    var passed = 0
    var failed = 0
    var _out = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")

    for i in range(len(tests)):
        var name = tests[i]
        try:
            if name == "test_strategy_values":
                test_strategy_values()
            if name == "test_strategy_copy":
                test_strategy_copy()
            if name == "test_group_path_create":
                test_group_path_create()
            if name == "test_group_path_routes":
                test_group_path_routes()
            if name == "test_group_resolve_path":
                test_group_resolve_path()
            if name == "test_group_resolve_prefix":
                test_group_resolve_prefix()
            if name == "test_group_header_create":
                test_group_header_create()
            if name == "test_group_header_routes":
                test_group_header_routes()
            if name == "test_group_header_resolve_path":
                test_group_header_resolve_path()
            if name == "test_group_query_create":
                test_group_query_create()
            if name == "test_group_query_routes":
                test_group_query_routes()
            if name == "test_parse_vnd_header":
                test_parse_vnd_header()
            if name == "test_parse_vnd_header_v3":
                test_parse_vnd_header_v3()
            if name == "test_parse_version_param":
                test_parse_version_param()
            if name == "test_parse_empty_header":
                test_parse_empty_header()
            if name == "test_parse_unrelated_header":
                test_parse_unrelated_header()
            if name == "test_parse_vnd_without_suffix":
                test_parse_vnd_without_suffix()
            if name == "test_parse_version_param_with_trailing_params":
                test_parse_version_param_with_trailing_params()
            if name == "test_extract_query_version_present":
                test_extract_query_version_present()
            if name == "test_extract_query_version_missing":
                test_extract_query_version_missing()
            if name == "test_extract_query_version_empty_dict":
                test_extract_query_version_empty_dict()
            if name == "test_group_versions_path":
                test_group_versions_path()
            if name == "test_version_check_mismatch_returns_406":
                test_version_check_mismatch_returns_406()
            if name == "test_version_check_match_reaches_handler":
                test_version_check_match_reaches_handler()
            if name == "test_version_check_unconfigured_passes_through":
                test_version_check_unconfigured_passes_through()
            passed += 1
            var _out2 = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")
            _ = _out2(PythonObject("  PASS: " + name + "\n"))
        except:
            failed += 1
            var _out2 = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")
            _ = _out2(PythonObject("  FAIL: " + name + "\n"))

    var _py_str = Python.evaluate("lambda v: str(v)")
    var total = passed + failed
    _ = _out(PythonObject(
        "\nResults: " + String(_py_str(PythonObject(passed))) + "/"
        + String(_py_str(PythonObject(total))) + " passed\n"
    ))
    # Counted failures are worthless unless they reach the runner, which
    # reads the exit status: nothing above ever propagated one, so a red
    # file printed "Results: 22/23" and still exited 0.
    if failed > 0:
        raise Error(
            String(failed) + "/" + String(total) + " versioning tests failed"
        )
