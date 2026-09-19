"""Tests for Nova Observability — metrics, health checks, structured logs.

Covers:
- Prometheus metric registration & updates (counter/gauge/histogram)
- Prometheus text-format rendering
- MetricsMiddleware via TestClient (/metrics endpoint + auto-collect)
- Health check registration & liveness/readiness endpoints
- Structured JSON logging + LoggerConfig level filter
"""

from std.collections import List
from std.python import Python, PythonObject
from json.prelude import loads
from nova.http import Response

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http.responses import text
from nova.testing.client import TestClient, body_text

from nova.observability.metrics import (
    metrics_counter,
    metrics_gauge,
    metrics_histogram,
    metrics_inc,
    metrics_set,
    metrics_gauge_add,
    metrics_observe,
    metrics_render,
    metrics_reset,
    MetricsMiddleware,
    metrics_handler,
)
from nova.observability.health import (
    HealthRegistry,
    liveness_handler,
    readiness_handler,
    health_register,
    health_register_from_bool,
    health_clear,
    health_check_count,
    health_has_check,
    health_status_json,
    health_ready_json,
)
from nova.observability.logger import (
    LoggerConfig,
    log_json,
    log_info,
    log_warn,
    log_error,
    fields_of,
    fields_of_str,
    fields_of_str_str,
    LOG_LEVEL_DEBUG,
    LOG_LEVEL_INFO,
    LOG_LEVEL_WARN,
    LOG_LEVEL_ERROR,
)


# ── Helpers ──────────────────────────────────────────────────────────────

def assert_true(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


def assert_eq_str(a: String, b: String, msg: String) raises:
    if a != b:
        raise Error(
            "FAIL: " + msg + " (expected '" + b + "', got '" + a + "')"
        )


def assert_contains(s: String, sub: String, msg: String) raises:
    if not _has_substring(s, sub):
        raise Error("FAIL: " + msg + " (missing '" + sub + "' in '" + s + "')")


def _has_substring(s: String, sub: String) -> Bool:
    var sn = s.byte_length()
    var subn = sub.byte_length()
    if subn > sn or subn == 0:
        return subn == 0
    var sp = s.unsafe_ptr()
    var sbp = sub.unsafe_ptr()
    for i in range(sn - subn + 1):
        var matched = True
        for j in range(subn):
            if sp.unsafe_offset(i + j)[] != sbp.unsafe_offset(j)[]:
                matched = False
                break
        if matched:
            return True
    return False


def _body_str(resp: Response) raises -> String:
    return body_text(resp)


# ── Handlers ─────────────────────────────────────────────────────────────

def _ok(req: NovaRequest) raises -> Response:
    return text("ok", 200)


def _slow(req: NovaRequest) raises -> Response:
    return text("slow", 200)


# ═══════════════════════════════════════════════════════════════════════
# Metrics: registration & updates
# ═══════════════════════════════════════════════════════════════════════

def test_counter_inc() raises:
    metrics_reset()
    metrics_counter("test_requests", "Total test requests")
    metrics_inc("test_requests")
    metrics_inc("test_requests")
    metrics_inc("test_requests", 2)
    var body = metrics_render()
    assert_contains(body, "# HELP test_requests Total test requests", "counter help")
    assert_contains(body, "# TYPE test_requests counter", "counter type")
    assert_contains(body, "test_requests 4", "counter value after 3+2 incs")
    print("[PASS] metrics_counter_inc")


def test_gauge_set_add() raises:
    metrics_reset()
    metrics_gauge("test_connections", "Active connections")
    metrics_set("test_connections", 5.0)
    var body = metrics_render()
    assert_contains(body, "test_connections 5.0", "gauge set")
    metrics_gauge_add("test_connections", 1.0)
    body = metrics_render()
    assert_contains(body, "test_connections 6.0", "gauge add")
    metrics_gauge_add("test_connections", -1.0)
    body = metrics_render()
    assert_contains(body, "test_connections 5.0", "gauge sub")
    print("[PASS] metrics_gauge_set_add")


def test_histogram_observe() raises:
    metrics_reset()
    var buckets = List[String]()
    buckets.append("0.1")
    buckets.append("0.5")
    buckets.append("1.0")
    metrics_histogram("test_latency", "Latency in seconds", buckets)
    metrics_observe("test_latency", 0.05)
    metrics_observe("test_latency", 0.2)
    metrics_observe("test_latency", 0.8)
    metrics_observe("test_latency", 2.0)
    var body = metrics_render()
    assert_contains(body, "# TYPE test_latency histogram", "histogram type")
    assert_contains(body, 'test_latency_bucket{le="0.1"} 1', "bucket <=0.1")
    assert_contains(body, 'test_latency_bucket{le="0.5"} 2', "bucket <=0.5")
    assert_contains(body, 'test_latency_bucket{le="1.0"} 3', "bucket <=1.0")
    assert_contains(body, 'test_latency_bucket{le="+Inf"} 4', "+Inf bucket")
    assert_contains(body, "test_latency_count 4", "histogram count")
    assert_contains(body, "test_latency_sum", "histogram sum present")
    print("[PASS] metrics_histogram_observe")


def test_histogram_default_buckets() raises:
    metrics_reset()
    metrics_histogram("test_default_buckets", "Default buckets")
    metrics_observe("test_default_buckets", 0.001)
    var body = metrics_render()
    assert_contains(body, 'test_default_buckets_bucket{le="0.005"} 1', "default bucket 0.005")
    assert_contains(body, 'test_default_buckets_bucket{le="10"} 1', "default bucket 10")
    print("[PASS] metrics_histogram_default_buckets")


def test_metrics_render_empty() raises:
    metrics_reset()
    var body = metrics_render()
    assert_eq_str(body, "", "empty render")
    print("[PASS] metrics_render_empty")


# ═══════════════════════════════════════════════════════════════════════
# MetricsMiddleware + /metrics endpoint
# ═══════════════════════════════════════════════════════════════════════

def test_metrics_middleware_collects() raises:
    metrics_reset()
    var app = Nova()
    app.enable_metrics("/metrics")
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    # First request to /hi
    var r1 = client.get("/hi")
    assert_true(r1.status == 200, "/hi → 200")

    # Second request
    var r2 = client.get("/hi")
    assert_true(r2.status == 200, "/hi → 200 (2nd)")

    # Fetch /metrics — must NOT be excluded from counting
    var m = client.get("/metrics")
    assert_true(m.status == 200, "/metrics → 200")
    var mbody = _body_str(m)
    assert_contains(mbody, "# TYPE nova_http_requests_total counter", "req counter registered")
    assert_contains(mbody, "nova_http_requests_total 2", "two tracked requests")
    assert_contains(mbody, "# TYPE nova_http_active_connections gauge", "gauge registered")
    assert_contains(mbody, "# TYPE nova_http_request_duration_seconds histogram", "histogram registered")
    print("[PASS] metrics_middleware_collects")


def test_metrics_middleware_excludes_self() raises:
    metrics_reset()
    var app = Nova()
    app.enable_metrics("/metrics")
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    # One app request + one /metrics fetch
    _ = client.get("/hi")
    var m = client.get("/metrics")
    var mbody = _body_str(m)
    # /metrics request itself must not increment the counter
    assert_contains(mbody, "nova_http_requests_total 1", "metrics path excluded from count")
    print("[PASS] metrics_middleware_excludes_self")


def test_metrics_custom_path() raises:
    metrics_reset()
    var app = Nova()
    app.enable_metrics("/prom")
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)
    _ = client.get("/hi")
    var m = client.get("/prom")
    assert_true(m.status == 200, "custom metrics path → 200")
    var mbody = _body_str(m)
    assert_contains(mbody, "nova_http_requests_total 1", "custom path works")
    print("[PASS] metrics_custom_path")


# ═══════════════════════════════════════════════════════════════════════
# Health checks
# ═══════════════════════════════════════════════════════════════════════

def test_health_register_and_count() raises:
    health_clear()
    health_register("db", Python.evaluate("lambda: True"))
    health_register("cache", Python.evaluate("lambda: False"))
    assert_true(health_check_count() == 2, "two checks registered")
    assert_true(health_has_check("db"), "db check present")
    assert_true(not health_has_check("missing"), "missing check absent")
    health_clear()
    assert_true(health_check_count() == 0, "cleared to zero")
    print("[PASS] health_register_and_count")


def test_health_register_from_bool() raises:
    health_clear()
    health_register_from_bool("engine", True)
    health_register_from_bool("disk", False)
    assert_true(health_check_count() == 2, "two static checks")
    var ready = health_ready_json()
    assert_contains(ready, '"status":"unready"', "one unhealthy → unready")
    assert_contains(ready, '"engine":{"ok":true', "engine ok")
    assert_contains(ready, '"disk":{"ok":false', "disk not ok")
    health_clear()
    print("[PASS] health_register_from_bool")


def test_health_status_json() raises:
    var s = health_status_json()
    assert_eq_str(s, '{"status":"ok"}', "liveness json")
    print("[PASS] health_status_json")


def test_health_ready_all_pass() raises:
    health_clear()
    health_register("db", Python.evaluate("lambda: True"))
    var ready = health_ready_json()
    assert_contains(ready, '"status":"ready"', "all healthy → ready")
    assert_contains(ready, '"db":{"ok":true', "db detail")
    health_clear()
    print("[PASS] health_ready_all_pass")


def test_health_ready_tuple_detail() raises:
    health_clear()
    health_register(
        "redis", Python.evaluate("lambda: (False, 'connection refused')")
    )
    var ready = health_ready_json()
    assert_contains(ready, '"status":"unready"', "tuple false → unready")
    assert_contains(ready, 'connection refused', "detail string surfaced")
    health_clear()
    print("[PASS] health_ready_tuple_detail")


def test_health_ready_exception_is_unhealthy() raises:
    health_clear()
    health_register("flakey", Python.evaluate("lambda: (_ for _ in ()).throw(RuntimeError('boom'))"))
    var ready = health_ready_json()
    assert_contains(ready, '"status":"unready"', "exception → unready")
    assert_contains(ready, "boom", "exception message surfaced")
    health_clear()
    print("[PASS] health_ready_exception_is_unhealthy")


def test_health_ready_detail_is_valid_json() raises:
    """The readiness body stays JSON whatever a check reports.

    Two sources of detail text are outside this framework's control: the
    second element of a check's tuple, and "check raised: <exception
    message>". Both routinely carry quotes, backslashes and newlines, so
    the body is both parsed and compared character by character. Reading
    it with a parser is the point — an unescaped quote used to produce
    bytes no parser accepts.
    """
    var quote = String(Python.evaluate("lambda: chr(34)")())
    var backslash = String(Python.evaluate("lambda: chr(92)")())
    var newline = String(Python.evaluate("lambda: chr(10)")())

    health_clear()
    health_register(
        "disk",
        Python.evaluate("lambda: (True, 'q' + chr(34) + chr(92) + chr(10) + 'end')"),
    )
    var doc = loads(health_ready_json().copy())
    var got = String(doc["checks"]["disk"]["detail"].string_value())
    var want = "q" + quote + backslash + newline + "end"
    assert_true(got == want, "detail survives the round trip byte for byte")

    # Same through the exception path, where nova composes the text itself
    # from a message it did not write.
    health_clear()
    health_register("db", Python.evaluate("lambda: int('x' + chr(34))"))
    var raised = loads(health_ready_json().copy())
    assert_true(
        String(raised["status"].string_value()) == "unready",
        "raising check is unready",
    )
    var rdetail = String(raised["checks"]["db"]["detail"].string_value())
    assert_true(rdetail.find(quote) >= 0, "exception message keeps its quote")
    health_clear()
    print("[PASS] health_ready_detail_is_valid_json")


def test_health_endpoints_via_client() raises:
    health_clear()
    var app = Nova()
    app.health("/health", "/ready")
    app.get("/hi", _ok)
    health_register("db", Python.evaluate("lambda: True"))
    var client = TestClient.from_app(app)

    var l = client.get("/health")
    assert_true(l.status == 200, "liveness → 200")
    assert_contains(_body_str(l), '"status":"ok"', "liveness body")

    var r = client.get("/ready")
    assert_true(r.status == 200, "readiness all-ok → 200")
    assert_contains(_body_str(r), '"status":"ready"', "readiness body")

    health_register("cache", Python.evaluate("lambda: False"))
    var r2 = client.get("/ready")
    assert_true(r2.status == 503, "readiness failing → 503")
    health_clear()
    print("[PASS] health_endpoints_via_client")


def test_health_registry_builder() raises:
    health_clear()
    var reg = HealthRegistry()
    reg.register("a", Python.evaluate("lambda: True"))
    reg.register_bool("b", False)
    assert_true(reg.count() == 2, "builder count")
    assert_true(reg.has("a"), "builder has a")
    health_clear()
    print("[PASS] health_registry_builder")


# ═══════════════════════════════════════════════════════════════════════
# Structured logging
# ═══════════════════════════════════════════════════════════════════════

def test_log_json_emits() raises:
    # Should not raise; output goes to stderr (captured by CI logs).
    log_json("info", "test log record")
    log_info("info level")
    log_warn("warn level")
    log_error("error level")
    print("[PASS] log_json_emits")


def test_log_fields_helpers() raises:
    var f1 = fields_of_str("status", "200")
    var f2 = fields_of_str_str("a", "1", "b", "2")
    var pairs = Python.list()
    pairs.append(Python.evaluate("lambda: ('k', 42)")())
    var f3 = fields_of(pairs)
    var n3 = Int(py=Python.int(Python.evaluate("lambda d: len(d)")(f3)))
    assert_true(n3 == 1, "fields_of length")
    log_info("with fields", f1)
    log_info("two fields", f2)
    log_info("typed field", f3)
    print("[PASS] log_fields_helpers")


def test_logger_config_level_filter() raises:
    var cfg = LoggerConfig(min_level=LOG_LEVEL_WARN, prefix="[X] ")
    # debug/info are below warn → dropped (no crash)
    cfg.emit("debug", "dropped")
    cfg.emit("info", "dropped")
    # warn/error pass through
    cfg.emit("warn", "kept warn")
    cfg.emit("error", "kept error")
    print("[PASS] logger_config_level_filter")


def test_logger_config_rank() raises:
    assert_true(LoggerConfig._level_rank("debug") == 0, "debug rank")
    assert_true(LoggerConfig._level_rank("info") == 1, "info rank")
    assert_true(LoggerConfig._level_rank("warn") == 2, "warn rank")
    assert_true(LoggerConfig._level_rank("error") == 3, "error rank")
    print("[PASS] logger_config_rank")


# ── Runner ───────────────────────────────────────────────────────────────

def main() raises:
    test_counter_inc()
    test_gauge_set_add()
    test_histogram_observe()
    test_histogram_default_buckets()
    test_metrics_render_empty()
    test_metrics_middleware_collects()
    test_metrics_middleware_excludes_self()
    test_metrics_custom_path()
    test_health_register_and_count()
    test_health_register_from_bool()
    test_health_status_json()
    test_health_ready_all_pass()
    test_health_ready_tuple_detail()
    test_health_ready_exception_is_unhealthy()
    test_health_ready_detail_is_valid_json()
    test_health_endpoints_via_client()
    test_health_registry_builder()
    test_log_json_emits()
    test_log_fields_helpers()
    test_logger_config_level_filter()
    test_logger_config_rank()

    print("")
    print("All observability tests passed!")
