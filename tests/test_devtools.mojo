# ── DevTools tests ────────────────────────────────────────────────────
# Tests for route listing, request logging, ORM profiling,
# middleware timeline, and status API.

from std.python import Python, PythonObject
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
    test_devtools_status()
    test_devtools_clear_logs()
    test_devtools_set_max_logs()
    print()
    print("-" * 60)
    print("ALL DEVTOOLS TESTS PASSED (10/10)")
