"""Tests for nova.routing.versioning — strategies, groups, version parsing."""

from flare.http import Response
from std.python import Python, PythonObject
from std.collections import List, Dict

from nova.routing.versioning import (
    Strategy, VersionedGroup, VersionedRouteRecord,
    parse_version_header, extract_query_version,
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


# ── Test runner ───────────────────────────────────────────────────────


def main() raises:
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
    tests.append("test_extract_query_version_present")
    tests.append("test_extract_query_version_missing")
    tests.append("test_extract_query_version_empty_dict")
    tests.append("test_group_versions_path")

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
            if name == "test_extract_query_version_present":
                test_extract_query_version_present()
            if name == "test_extract_query_version_missing":
                test_extract_query_version_missing()
            if name == "test_extract_query_version_empty_dict":
                test_extract_query_version_empty_dict()
            if name == "test_group_versions_path":
                test_group_versions_path()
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
