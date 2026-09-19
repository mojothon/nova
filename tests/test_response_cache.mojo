"""Tests for nova.cache — CacheConfig, ResponseCache, ETag generation, CacheMiddleware install."""

from std.python import Python, PythonObject
from std.collections import List

from nova.cache.types import (
    CacheConfig, ResponseCache, CacheMiddleware, _gen_etag,
)


def assert_true(cond: Bool, msg: String = "") raises:
    if not cond:
        raise Error("ASSERTION FAILED" + (" — " + msg if msg != "" else ""))


def assert_false(cond: Bool, msg: String = "") raises:
    if cond:
        raise Error("ASSERTION FAILED: " + (" — " + msg if msg != "" else ""))


def assert_equal(a: Int, b: Int, msg: String = "") raises:
    if a != b:
        var _py_str = Python.evaluate("lambda v: str(v)")
        var s = String(_py_str(Python.int(a))) + " != " + String(_py_str(Python.int(b)))
        raise Error("ASSERTION FAILED: " + s + ((" — " + msg) if msg != "" else ""))


# ── Tests: ETag generation ─────────────────────────────────────────────


def test_etag_generation() raises:
    """_gen_etag produces consistent hash for same input."""
    var body = List[UInt8]()
    body.resize(11, UInt8(0))
    body[0] = UInt8(104)  # h
    body[1] = UInt8(101)  # e
    body[2] = UInt8(108)  # l
    body[3] = UInt8(108)  # l
    body[4] = UInt8(111)  # o
    body[5] = UInt8(32)   # space
    body[6] = UInt8(119)  # w
    body[7] = UInt8(111)  # o
    body[8] = UInt8(114)  # r
    body[9] = UInt8(108)  # l
    body[10] = UInt8(100) # d

    var etag1 = _gen_etag(body)
    var etag2 = _gen_etag(body)
    assert_true(etag1.byte_length() > 0, "etag should not be empty")
    assert_true(etag1 == etag2, "same body → same etag")

    # Different body → different etag
    var body2 = List[UInt8]()
    body2.resize(12, UInt8(0))
    body2[0] = UInt8(104)
    body2[1] = UInt8(101)
    body2[2] = UInt8(108)
    body2[3] = UInt8(108)
    body2[4] = UInt8(111)
    body2[5] = UInt8(32)
    body2[6] = UInt8(119)
    body2[7] = UInt8(111)
    body2[8] = UInt8(114)
    body2[9] = UInt8(108)
    body2[10] = UInt8(100)
    body2[11] = UInt8(50)

    var etag3 = _gen_etag(body2)
    assert_true(etag1 != etag3, "different body → different etag")


def test_etag_starts_with_quote() raises:
    """ETag is wrapped in double quotes per HTTP spec."""
    var body = List[UInt8]()
    body.resize(1, UInt8(0))
    body[0] = UInt8(97)
    var etag = _gen_etag(body)
    assert_true(String(etag[byte=0:1]) == '"', "etag starts with quote")


# ── Tests: ResponseCache ───────────────────────────────────────────────


def test_cache_get_miss() raises:
    var cache = ResponseCache()
    var val = cache.get("nonexistent")
    # Python dict.get returns None when key is absent
    var is_none = Python.evaluate("lambda v: v is None")(val)
    assert_true(Int(py=Python.int(is_none)) != 0, "get miss returns None")


def test_cache_set_and_get() raises:
    var cache = ResponseCache()
    var body = List[UInt8]()
    body.resize(4, UInt8(0))
    body[0] = UInt8(99); body[1] = UInt8(97); body[2] = UInt8(99); body[3] = UInt8(104)

    cache.set("key1", '"abc123"', body, "text/plain", 200, 60.0)
    var entry = cache.get("key1")
    var py_len = Python.evaluate("lambda x: len(x)")
    var entry_str = Python.evaluate("lambda v: str(v)")(entry)
    assert_true(
        Int(py=Python.int(py_len(entry_str))) > 0,
        "cache hit returns entry",
    )
    assert_true(String(entry["etag"]) == '"abc123"', "cached etag matches")


def test_cache_size() raises:
    var cache = ResponseCache()
    assert_equal(cache.size(), 0, "fresh cache is empty")
    var body = List[UInt8]()
    body.resize(1, UInt8(0))
    body[0] = UInt8(120)
    cache.set("k1", '"e1"', body, "text/plain", 200, 60.0)
    assert_equal(cache.size(), 1, "size = 1 after set")
    cache.set("k2", '"e2"', body, "text/plain", 200, 60.0)
    assert_equal(cache.size(), 2, "size = 2 after set")


def test_cache_invalidate() raises:
    var cache = ResponseCache()
    var body = List[UInt8]()
    body.resize(1, UInt8(0))
    body[0] = UInt8(120)
    cache.set("k1", '"e1"', body, "text/plain", 200, 60.0)
    cache.set("k2", '"e2"', body, "text/plain", 200, 60.0)
    assert_equal(cache.size(), 2)
    cache.invalidate_key("k1")
    assert_equal(cache.size(), 1, "after invalidate k1")
    cache.invalidate_prefix("k")
    assert_equal(cache.size(), 0, "after invalidate prefix")


def test_cache_clear() raises:
    var cache = ResponseCache()
    var body = List[UInt8]()
    body.resize(1, UInt8(0))
    body[0] = UInt8(120)
    var _py_str = Python.evaluate("lambda v: str(v)")
    for i in range(5):
        cache.set(
            "k" + String(_py_str(Python.int(i))),
            '"e"',
            body,
            "text/plain",
            200,
            60.0,
        )
    assert_equal(cache.size(), 5)
    cache.clear()
    assert_equal(cache.size(), 0, "clear empties")


def test_cache_keys() raises:
    var cache = ResponseCache()
    var body = List[UInt8]()
    body.resize(1, UInt8(0))
    body[0] = UInt8(120)
    cache.set("a", '"e"', body, "text/plain", 200, 60.0)
    cache.set("b", '"e"', body, "text/plain", 200, 60.0)
    cache.set("c", '"e"', body, "text/plain", 200, 60.0)
    var keys = cache.keys()
    assert_equal(len(keys), 3, "3 keys")


# ── Tests: CacheConfig ────────────────────────────────────────────────


def test_config_defaults() raises:
    var c = CacheConfig()
    assert_true(c.ttl_seconds > 0, "default ttl > 0")
    assert_equal(c.max_entries, 1000, "default max_entries")
    assert_equal(len(c.cacheable_methods), 1, "default: 1 method")
    assert_equal(len(c.cacheable_statuses), 1, "default: 1 status")


def test_config_permissive() raises:
    var c = CacheConfig.permissive(ttl_sec=30.0)
    assert_true(c.ttl_seconds == 30.0, "permissive honours ttl_sec")
    assert_equal(c.max_entries, 1000, "permissive keeps default entries")
    assert_true(c.backend == "memory", "permissive stays in-process")


def test_config_production() raises:
    var c = CacheConfig.production(ttl_sec=15.0, max_entries=2000)
    assert_equal(c.max_entries, 2000, "production max_entries")
    assert_equal(len(c.cacheable_statuses), 2, "production: 2 statuses")


# ── Tests: CacheMiddleware ────────────────────────────────────────────


def test_middleware_create() raises:
    var mw = CacheMiddleware.permissive()
    var handler = mw.install()
    # install() succeeds without error → handler is valid
    # (cannot directly inspect MiddlewareHandler internals)
    assert_true(True, "install() succeeds")


def test_middleware_production() raises:
    var mw = CacheMiddleware.production()
    var handler = mw.install()
    assert_true(True, "production install() succeeds")


def test_middleware_copy() raises:
    var mw1 = CacheMiddleware.permissive(ttl_sec=10.0)
    var mw2 = mw1.copy()
    # Copy should have same config values
    assert_equal(mw2._config.max_entries, mw1._config.max_entries, "copy preserves config")


# ── Test runner ───────────────────────────────────────────────────────


def main() raises:
    var tests = List[String]()
    tests.append("test_etag_generation")
    tests.append("test_etag_starts_with_quote")
    tests.append("test_cache_get_miss")
    tests.append("test_cache_set_and_get")
    tests.append("test_cache_size")
    tests.append("test_cache_invalidate")
    tests.append("test_cache_clear")
    tests.append("test_cache_keys")
    tests.append("test_config_defaults")
    tests.append("test_config_permissive")
    tests.append("test_config_production")
    tests.append("test_middleware_create")
    tests.append("test_middleware_production")
    tests.append("test_middleware_copy")

    var passed = 0
    var failed = 0
    var _out = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")

    for i in range(len(tests)):
        var name = tests[i]
        try:
            if name == "test_etag_generation":
                test_etag_generation()
            if name == "test_etag_starts_with_quote":
                test_etag_starts_with_quote()
            if name == "test_cache_get_miss":
                test_cache_get_miss()
            if name == "test_cache_set_and_get":
                test_cache_set_and_get()
            if name == "test_cache_size":
                test_cache_size()
            if name == "test_cache_invalidate":
                test_cache_invalidate()
            if name == "test_cache_clear":
                test_cache_clear()
            if name == "test_cache_keys":
                test_cache_keys()
            if name == "test_config_defaults":
                test_config_defaults()
            if name == "test_config_permissive":
                test_config_permissive()
            if name == "test_config_production":
                test_config_production()
            if name == "test_middleware_create":
                test_middleware_create()
            if name == "test_middleware_production":
                test_middleware_production()
            if name == "test_middleware_copy":
                test_middleware_copy()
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

    # Counted failures are worthless unless they reach the runner: every
    # segment is judged by this process's exit status (run_tests.sh sets
    # -o pipefail), so reporting "22/23" while exiting 0 keeps a red suite
    # green. Raise instead of silently returning.
    if failed > 0:
        raise Error(String(failed) + "/" + String(total) + " tests failed")
