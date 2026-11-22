# ── DevTools tests ────────────────────────────────────────────────────
# Tests for route listing, request logging, ORM profiling,
# middleware timeline, and status API.

from std.python import Python, PythonObject

from nova.http import Response

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http.responses import text, json
from nova.testing.client import TestClient, body_text
from nova.devtools import (
    DevTools,
    RouteInfo,
    RequestLogEntry,
    OrmLogEntry,
    MiddlewareTimelineEntry,
)
from nova.orm import SQLiteDriver, Engine, NovaModel


# ── Test model ──────────────────────────────────────────────────────


struct User(NovaModel):
    var id: Int
    var name: String
    var email: String
    var role: String

    def __init__(out self):
        self.id = 0
        self.name = ""
        self.email = ""
        self.role = "user"

    @staticmethod
    def table_name() -> String:
        return "users"

    def values(self) raises -> PythonObject:
        var v = Python.list()
        _ = v.append(self.name)
        _ = v.append(self.email)
        _ = v.append(self.role)
        return v

    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()
        _ = v.append("name")
        _ = v.append("email")
        _ = v.append("role")
        return v


# ── Helpers ─────────────────────────────────────────────────────────


def _assert_true(v: Bool, msg: String) raises:
    if not v:
        raise Error("FAIL: " + msg)

def _assert_equal_int(a: Int, b: Int, msg: String) raises:
    if a != b:
        raise Error("FAIL: " + msg)

def _assert_equal_str(a: String, b: String, msg: String) raises:
    if a != b:
        raise Error("FAIL: " + msg)


# ── Tests: RouteInfo ────────────────────────────────────────────────


def test_route_info_create() raises:
    var ri = RouteInfo(method="GET", path="/api/users", handler_name="list_users", description="List all users")
    _assert_equal_str(ri.method, "GET", "method")
    _assert_equal_str(ri.path, "/api/users", "path")

    var py = ri.to_py()
    _assert_equal_str(String(py["method"]), "GET", "py method")
    _assert_equal_str(String(py["path"]), "/api/users", "py path")
    _assert_equal_str(String(py["handler"]), "list_users", "py handler")
    _assert_equal_str(String(py["description"]), "List all users", "py desc")
    print("[OK] test_route_info_create passed")


def test_route_info_defaults() raises:
    var ri = RouteInfo()
    _assert_equal_str(ri.method, "", "default method")
    _assert_equal_str(ri.path, "", "default path")
    print("[OK] test_route_info_defaults passed")


# ── Tests: DevTools ─────────────────────────────────────────────────


def test_devtools_create() raises:
    var dev = DevTools()
    _assert_equal_int(dev.get_route_count(), 0, "empty routes")
    _assert_equal_int(dev.get_request_log_count(), 0, "empty request logs")
    _assert_equal_int(dev.get_orm_log_count(), 0, "empty ORM logs")
    print("[OK] test_devtools_create passed")


def test_devtools_add_route() raises:
    var dev = DevTools()
    dev.add_route("GET", "/api/users", "list_users", "List users")
    dev.add_route("POST", "/api/users", "create_user", "Create user")
    _assert_equal_int(dev.get_route_count(), 2, "2 routes")

    var routes = dev.list_routes_json()
    _assert_equal_int(len(routes), 2, "2 route dicts")
    _assert_equal_str(String(routes[0]["method"]), "GET", "first route GET")
    _assert_equal_str(String(routes[1]["method"]), "POST", "second route POST")
    print("[OK] test_devtools_add_route passed")


def test_devtools_request_logging() raises:
    var dev = DevTools()
    var mw_names = Python.list()
    _ = mw_names.append("CORS")
    _ = mw_names.append("Recovery")
    _ = mw_names.append("Logger")

    dev.log_request("GET", "/api/hello", 200, 12.5, mw_names)
    dev.log_request("POST", "/api/data", 201, 45.3, mw_names)
    _assert_equal_int(dev.get_request_log_count(), 2, "2 requests logged")

    var logs = dev.get_request_logs_json()
    _assert_equal_int(len(logs), 2, "2 request log dicts")
    _assert_equal_str(String(logs[0]["method"]), "GET", "first req method")
    _assert_equal_str(String(logs[0]["path"]), "/api/hello", "first req path")

    var n = Int(py=Python.int(logs[0]["status"]))
    _assert_equal_int(n, 200, "first req status")

    print("[OK] test_devtools_request_logging passed")


def test_devtools_orm_profiling() raises:
    var dev = DevTools()
    var engine = Engine.connect("sqlite:///:memory:")
    dev.enable_orm_profiling(engine)
    var active = Int(py=Python.int(
        Python.evaluate("lambda d: d.get('active', 0)")(dev.orm_engine)
    ))
    _assert_true(active != 0, "ORM profiling enabled")

    # Real engine queries are auto-recorded (real wiring, not fake)
    engine.create_table[User]()
    var u = User()
    u.name = "Alice"
    u.email = "alice@x.com"
    u.role = "admin"
    _ = engine.save[User](u)
    var rows = engine.find_all[User]()
    _assert_equal_int(len(rows), 1, "1 row persisted")
    _ = engine.count[User]()

    var n_auto = dev.get_orm_log_count()
    _assert_true(n_auto >= 4, "engine queries auto-logged")

    var logs = dev.get_orm_logs_json()
    var sql0 = String(logs[0]["sql"])
    _assert_true(sql0.find("CREATE TABLE") >= 0, "first entry is DDL")
    var rc0 = Int(py=Python.int(logs[0]["row_count"]))
    # sqlite reports cursor.rowcount = -1 for DDL (CREATE TABLE)
    _assert_true(rc0 >= -1, "row_count present")
    var dur0 = Float64(py=Python.float(logs[0]["duration_ms"]))
    _assert_true(dur0 >= 0.0, "duration present")

    # Manual logging still works alongside auto-logging
    var params = Python.list()
    _ = params.append("Users")
    dev.log_orm_query("SELECT * FROM t WHERE name=?", params, 2.3, 5)
    _assert_equal_int(dev.get_orm_log_count(), n_auto + 1, "manual + auto logs")

    # Detaching the engine profiler stops auto-recording
    dev.disable_orm_profiling()
    engine.disable_profiling()
    _ = engine.count[User]()
    _assert_equal_int(
        dev.get_orm_log_count(), n_auto + 1, "no auto-log after disable"
    )
    _assert_true(
        Int(py=Python.int(Python.evaluate("lambda e: int(e is None)")(dev.orm_engine))) != 0,
        "ORM profiling disabled",
    )

    engine.close()
    print("[OK] test_devtools_orm_profiling passed")


def test_devtools_middleware_timeline() raises:
    var dev = DevTools()
    var entries = Python.list()
    var e1 = Python.dict()
    _ = e1.__setitem__("name", value=PythonObject("CORS"))
    _ = e1.__setitem__("start_ms", value=Python.float(0.0))
    _ = e1.__setitem__("end_ms", value=Python.float(1.5))
    _ = e1.__setitem__("duration_ms", value=Python.float(1.5))
    _ = entries.append(e1)
    var e2 = Python.dict()
    _ = e2.__setitem__("name", value=PythonObject("Logger"))
    _ = e2.__setitem__("start_ms", value=Python.float(1.5))
    _ = e2.__setitem__("end_ms", value=Python.float(3.2))
    _ = e2.__setitem__("duration_ms", value=Python.float(1.7))
    _ = entries.append(e2)

    dev.log_middleware_timeline(entries)
    dev.log_middleware_timeline(entries)

    var stats = dev.get_middleware_stats_json()
    _assert_true(len(stats) >= 2, "at least 2 stats entries")

    # Verify CORS stat
    var found_cors = False
    var found_logger = False
    for i in range(len(stats)):
        var s = stats[i]
        var name = String(s["name"])
        if name == "CORS":
            found_cors = True
            _assert_equal_int(Int(py=Python.int(s["count"])), 2, "CORS count")
        if name == "Logger":
            found_logger = True
            _assert_equal_int(Int(py=Python.int(s["count"])), 2, "Logger count")

    _assert_true(found_cors, "CORS in stats")
    _assert_true(found_logger, "Logger in stats")
    print("[OK] test_devtools_middleware_timeline passed")


def test_devtools_status() raises:
    var dev = DevTools()
    dev.add_route("GET", "/api/users", "list_users")

    var status = dev.status_json()
    _assert_true(Int(py=Python.int(status["routes_count"])) > 0, "status has routes")
    _assert_true(Int(py=Python.int(status["orm_profiling_active"])) == 0, "orm not active")

    print("[OK] test_devtools_status passed")


def test_devtools_clear_logs() raises:
    var dev = DevTools()
    var mw = Python.list()
    dev.log_request("GET", "/test", 200, 1.0, mw)
    dev.log_orm_query("SELECT 1", Python.list(), 0.1, 1)

    _assert_equal_int(dev.get_request_log_count(), 1, "1 req before clear")
    _assert_equal_int(dev.get_orm_log_count(), 1, "1 orm before clear")

    dev.clear_logs()
    _assert_equal_int(dev.get_request_log_count(), 0, "0 req after clear")
    _assert_equal_int(dev.get_orm_log_count(), 0, "0 orm after clear")
    print("[OK] test_devtools_clear_logs passed")


def test_devtools_set_max_logs() raises:
    var dev = DevTools()
    dev.set_max_logs(2)
    _assert_equal_int(dev.var_max_logs, 2, "max logs set")

    var mw = Python.list()
    dev.log_request("GET", "/1", 200, 1.0, mw)
    dev.log_request("GET", "/2", 200, 1.0, mw)
    dev.log_request("GET", "/3", 200, 1.0, mw)
    _assert_equal_int(dev.get_request_log_count(), 2, "pruned to 2")
    print("[OK] test_devtools_set_max_logs passed")


# ── Tests: HTTP mounting (register_routes / install) ────────────────


def _reset_devtools() raises:
    """Remove the sys._nova_devtools slot between tests for isolation."""
    var sys_mod = Python.import_module("sys")
    var _has = Python.evaluate("lambda m: hasattr(m, '_nova_devtools')")
    var _del = Python.evaluate("lambda m: delattr(m, '_nova_devtools')")
    if Int(py=Python.int(_has(sys_mod))) == 1:
        _del(sys_mod)


def _body_has(resp: Response, needle: String) raises -> Bool:
    return body_text(resp).find(needle) != -1


def h_mount_hello(req: NovaRequest) raises -> Response:
    return text("hello from devtools")


def h_mount_ping(req: NovaRequest) raises -> Response:
    return json('{"pong":true}')


def test_mount_register_routes() raises:
    _reset_devtools()
    var app = Nova()
    app.get("/hello", h_mount_hello)
    var dev = DevTools()
    dev.add_route("GET", "/hello", "h_mount_hello", "greeting")
    dev.register_routes(app)
    var client = TestClient.from_app(app)

    var r_status = client.get("/__nova__/status")
    _assert_true(r_status.status == 200, "status endpoint returns 200")
    var status_body = body_text(r_status)
    _assert_true(status_body.find("routes_count") != -1, "status reports routes_count")
    _assert_true(status_body.find("orm_profiling_active") != -1, "status reports orm_profiling_active")

    var r_routes = client.get("/__nova__/routes")
    _assert_true(r_routes.status == 200, "routes endpoint returns 200")
    _assert_true(_body_has(r_routes, "h_mount_hello"), "routes payload lists handler name")

    var r_orm = client.get("/__nova__/orm")
    _assert_true(r_orm.status == 200, "orm endpoint returns 200")

    var r_mw = client.get("/__nova__/middleware")
    _assert_true(r_mw.status == 200, "middleware endpoint returns 200")

    var r_missing = client.get("/__nova__/nope")
    _assert_true(r_missing.status == 404, "unknown /__nova__/* path returns 404")
    print("[OK] test_mount_register_routes passed")


def test_mount_request_logging_middleware() raises:
    _reset_devtools()
    var app = Nova()
    var dev = DevTools()
    dev.set_max_logs(50)
    app.get("/hello", h_mount_hello)
    dev.register_routes(app)
    app.add_middleware(dev.install())
    var client = TestClient.from_app(app)

    var r1 = client.get("/hello")
    _assert_true(r1.status == 200, "app route works through middleware")

    var r_req = client.get("/__nova__/requests")
    _assert_true(r_req.status == 200, "requests endpoint returns 200")
    var log_body = body_text(r_req)
    _assert_true(log_body.find("/hello") != -1, "request log records path")
    _assert_true(log_body.find("duration_ms") != -1, "request log records duration_ms")
    _assert_true(log_body.find("middleware_chain") != -1, "request log records middleware_chain")
    _assert_true(log_body.find("timestamp") != -1, "request log records timestamp")

    var r_mw = client.get("/__nova__/middleware")
    _assert_true(r_mw.status == 200, "middleware stats endpoint returns 200")
    var mw_body = body_text(r_mw)
    _assert_true(mw_body.find("devtools") != -1, "middleware stats name devtools")
    _assert_true(mw_body.find("avg_ms") != -1, "middleware stats avg_ms")
    _assert_true(mw_body.find("count") != -1, "middleware stats count")
    print("[OK] test_mount_request_logging_middleware passed")


def test_mount_orm_endpoint() raises:
    _reset_devtools()
    var app = Nova()
    var dev = DevTools()
    dev.register_routes(app)
    dev.log_orm_query("SELECT * FROM users", Python.list(), 1.5, 3)
    var client = TestClient.from_app(app)

    var r_orm = client.get("/__nova__/orm")
    _assert_true(r_orm.status == 200, "orm endpoint returns 200")
    _assert_true(_body_has(r_orm, "SELECT"), "orm payload includes recorded sql")
    print("[OK] test_mount_orm_endpoint passed")


def test_mount_max_logs_prune() raises:
    _reset_devtools()
    var app = Nova()
    var dev = DevTools()
    dev.set_max_logs(2)
    app.get("/ping", h_mount_ping)
    app.add_middleware(dev.install())
    var client = TestClient.from_app(app)

    _ = client.get("/ping")
    _ = client.get("/ping")
    _ = client.get("/ping")

    _assert_equal_int(dev.get_request_log_count(), 2, "request logs pruned to max_logs")
    _assert_equal_int(len(dev.mid_history), 2, "timelines pruned to max_logs")
    print("[OK] test_mount_max_logs_prune passed")


def test_mount_panel_html() raises:
    _reset_devtools()
    var app = Nova()
    var dev = DevTools()
    dev.add_route("GET", "/hello", "h_mount_hello", "greeting")
    dev.register_routes(app)
    var client = TestClient.from_app(app)

    var r_panel = client.get("/__nova__/")
    _assert_true(r_panel.status == 200, "panel endpoint returns 200")
    var panel_body = body_text(r_panel)
    _assert_true(panel_body.find("<!DOCTYPE html>") != -1, "panel is HTML document")
    _assert_true(panel_body.find("Nova DevTools") != -1, "panel has title")
    _assert_true(panel_body.find("bReqs") != -1, "panel embeds request table body id")
    _assert_true(panel_body.find("/__nova__/status") != -1, "panel fetches status endpoint")
    _assert_true(panel_body.find("Content-Security-Policy") != -1, "panel carries CSP meta")
    print("[OK] test_mount_panel_html passed")


def test_mount_mutators_reach_mounted_state() raises:
    """Mutators must reach the collections the middleware is writing into.

    ``install()`` / ``register_routes()`` publish this instance's Python
    collections on ``sys._nova_devtools`` and the middleware then appends
    into *those* objects.  A mutator that only touches the instance side
    (``clear_logs`` replaces the lists, ``set_max_logs`` /
    ``enable_orm_profiling`` / ``disable_orm_profiling`` change scalars)
    leaves the middleware writing into an orphaned list, or pruning with
    the old limit, or reporting a stale profiling flag on /__nova__/status.
    """
    _reset_devtools()
    var app = Nova()
    var dev = DevTools()
    app.get("/ping", h_mount_ping)
    dev.register_routes(app)
    app.add_middleware(dev.install())
    var client = TestClient.from_app(app)

    _ = client.get("/ping")
    _assert_equal_int(dev.get_request_log_count(), 1, "baseline: middleware record visible to the instance")

    # 1. clear_logs() must clear the list the middleware writes into
    dev.clear_logs()
    _assert_equal_int(dev.get_request_log_count(), 0, "clear_logs empties the instance view")
    _ = client.get("/ping")
    _assert_equal_int(
        dev.get_request_log_count(),
        1,
        "after clear_logs the middleware records into the cleared list, not an orphan",
    )

    # 2. set_max_logs() after install must reach the middleware's prune
    dev.set_max_logs(1)
    _ = client.get("/ping")
    _ = client.get("/ping")
    _assert_equal_int(
        dev.get_request_log_count(),
        1,
        "set_max_logs after install prunes the middleware's records",
    )

    # 3. the profiling flag must be the live one on /__nova__/status
    var engine = Engine.connect("sqlite:///:memory:")
    dev.enable_orm_profiling(engine)
    var r_on = client.get("/__nova__/status")
    _assert_true(
        _body_has(r_on, "\"orm_profiling_active\": 1"),
        "status reports profiling on after enable_orm_profiling",
    )
    dev.disable_orm_profiling()
    var r_off = client.get("/__nova__/status")
    _assert_true(
        _body_has(r_off, "\"orm_profiling_active\": 0"),
        "status reports profiling off after disable_orm_profiling",
    )
    print("[OK] test_mount_mutators_reach_mounted_state passed")


def test_mount_unmounted_404() raises:
    _reset_devtools()
    var app = Nova()
    app.get("/hello", h_mount_hello)
    var client = TestClient.from_app(app)

    var resp = client.get("/__nova__/status")
    _assert_true(resp.status == 404, "no devtools endpoints without register_routes")
    var panel = client.get("/__nova__/")
    _assert_true(panel.status == 404, "no panel route without register_routes")
    print("[OK] test_mount_unmounted_404 passed")


def test_mw_stats_aggregation_numerics() raises:
    """The avg/min/max triple of the middleware aggregation, numerically pinned.

    ``_compute_mw_stats`` was only ever checked for *count* — the three
    numbers it exists to produce (avg/min/max) were never read.  The min
    starts from a 999999.0 sentinel (a dropped or zeroed sentinel makes
    every min_ms read 0.0 or 999999.0), and the avg is a running total
    divided by n (a dropped accumulate or an off-by-one divisor passes a
    count-only test).
    """
    var dev = DevTools()

    def mk(name: String, dur: Float64) raises -> PythonObject:
        var e = Python.dict()
        _ = e.__setitem__("name", value=PythonObject(name))
        _ = e.__setitem__("start_ms", value=Python.float(0.0))
        _ = e.__setitem__("end_ms", value=Python.float(dur))
        _ = e.__setitem__("duration_ms", value=Python.float(dur))
        return e

    # CORS: 1.5 and 0.5 -> avg 1.0, min 0.5, max 1.5 (all exact in FP).
    var t1 = Python.list()
    _ = t1.append(mk("CORS", 1.5))
    _ = t1.append(mk("Logger", 0.1))
    dev.log_middleware_timeline(t1)
    var t2 = Python.list()
    _ = t2.append(mk("CORS", 0.5))
    _ = t2.append(mk("Logger", 0.2))
    dev.log_middleware_timeline(t2)
    var t3 = Python.list()
    _ = t3.append(mk("Logger", 0.3))
    dev.log_middleware_timeline(t3)

    var stats = dev.get_middleware_stats_json()
    var n = Int(py=Python.int(len(stats)))
    _assert_true(n == 2, "two middlewares aggregated, got " + String(n))
    for i in range(n):
        var s = stats[i]
        var name = String(s["name"])
        var cnt = Int(py=Python.int(s["count"]))
        var avg = Float64(py=Python.float(s["avg_ms"]))
        var mn = Float64(py=Python.float(s["min_ms"]))
        var mx = Float64(py=Python.float(s["max_ms"]))
        if name == "CORS":
            _assert_equal_int(cnt, 2, "CORS count")
            _assert_true(avg == 1.0, "CORS avg must be 1.0, got " + String(avg))
            _assert_true(mn == 0.5, "CORS min must be 0.5, got " + String(mn))
            _assert_true(mx == 1.5, "CORS max must be 1.5, got " + String(mx))
        if name == "Logger":
            _assert_equal_int(cnt, 3, "Logger count")
            _assert_true(
                abs(avg - 0.2) < 0.0000001,
                "Logger avg must be 0.2, got " + String(avg),
            )
            _assert_true(
                abs(mn - 0.1) < 0.0000001,
                "Logger min must be 0.1, got " + String(mn),
            )
            _assert_true(
                abs(mx - 0.3) < 0.0000001,
                "Logger max must be 0.3, got " + String(mx),
            )
    print("[OK] test_mw_stats_aggregation_numerics passed")


def main() raises:
    print("=== DevTools Tests ===")
    print()
    test_route_info_create()
    test_route_info_defaults()
    test_devtools_create()
    test_devtools_add_route()
    test_devtools_request_logging()
    test_devtools_orm_profiling()
    test_devtools_middleware_timeline()
    test_mw_stats_aggregation_numerics()
    test_devtools_status()
    test_devtools_clear_logs()
    test_devtools_set_max_logs()
    test_mount_register_routes()
    test_mount_request_logging_middleware()
    test_mount_orm_endpoint()
    test_mount_panel_html()
    test_mount_max_logs_prune()
    test_mount_mutators_reach_mounted_state()
    test_mount_unmounted_404()
    print()
    print("-" * 60)
    print("ALL DEVTOOLS TESTS PASSED (17/17)")
