# ── DevTools — developer utilities for Nova applications ─────────────
# Provides JSON APIs for introspection: route listing, request logging,
# ORM query profiling, and middleware execution timeline.
#
# Usage::
#
#     from nova.devtools import DevTools
#     var dev = DevTools()
#     dev.register_routes(router)     # attach /__nova__/* endpoints
#     dev.enable_request_logging()
#     dev.enable_orm_profiling(engine)

from std.python import Python, PythonObject
from nova.orm.engine import Engine


# ── Route descriptor ────────────────────────────────────────────────


struct RouteInfo(Copyable, ImplicitlyCopyable):
    """Metadata about a registered route."""
    var method: String
    var path: String
    var handler_name: String
    var description: String

    def __init__(out self, method: String = "", path: String = "", handler_name: String = "", description: String = ""):
        self.method = method
        self.path = path
        self.handler_name = handler_name
        self.description = description

    def to_py(self) raises -> PythonObject:
        """Convert to Python dict for JSON serialization."""
        var d = Python.dict()
        _ = d.__setitem__("method", value=PythonObject(self.method))
        _ = d.__setitem__("path", value=PythonObject(self.path))
        _ = d.__setitem__("handler", value=PythonObject(self.handler_name))
        _ = d.__setitem__("description", value=PythonObject(self.description))
        return d


# ── Request log entry ───────────────────────────────────────────────


struct RequestLogEntry(Copyable, ImplicitlyCopyable):
    """A recorded HTTP request/response pair."""
    var method: String
    var path: String
    var status: Int
    var duration_ms: Float64
    var timestamp: String
    var middleware_chain: PythonObject  # Python list of middleware names

    def __init__(out self) raises:
        self.method = ""
        self.path = ""
        self.status = 0
        self.duration_ms = 0.0
        self.timestamp = ""
        self.middleware_chain = Python.list()


# ── ORM query log entry ─────────────────────────────────────────────


struct OrmLogEntry(Copyable, ImplicitlyCopyable):
    """A recorded ORM query execution."""
    var sql: String
    var params: PythonObject  # Python list
    var duration_ms: Float64
    var row_count: Int
    var timestamp: String

    def __init__(out self) raises:
        self.sql = ""
        self.params = Python.list()
        self.duration_ms = 0.0
        self.row_count = 0
        self.timestamp = ""


# ── Middleware timeline entry ────────────────────────────────────────


struct MiddlewareTimelineEntry(Copyable, ImplicitlyCopyable):
    """Timing data for a single middleware in a request."""
    var name: String
    var start_ms: Float64
    var end_ms: Float64
    var duration_ms: Float64

    def __init__(out self):
        self.name = ""
        self.start_ms = 0.0
        self.end_ms = 0.0
        self.duration_ms = 0.0


# ── DevTools ─────────────────────────────────────────────────────────


struct DevTools(Copyable, ImplicitlyCopyable):
    """Central dev-tool registry for a Nova application.

    Collects routes, request logs, ORM query logs, and middleware
    timing data, then exposes them via JSON endpoints.
    """

    var routes: PythonObject           # Python list of RouteInfo dicts
    var request_logs: PythonObject     # Python list of request log dicts
    var orm_logs: PythonObject         # Python list of ORM query dicts
    var mid_history: PythonObject       # Python list of middleware timeline lists
    var route_names: PythonObject       # Python dict: path → handler_name
    var orm_engine: PythonObject        # Python dict with profiling metadata or Python None
    var var_max_logs: Int

    def __init__(out self) raises:
        self.routes = Python.list()
        self.request_logs = Python.list()
        self.orm_logs = Python.list()
        self.mid_history = Python.list()
        self.route_names = Python.dict()
        self.orm_engine = Python.evaluate("lambda: None")()
        self.var_max_logs = 1000

    # ── Route registration ──────────────────────────────────────────

    def add_route(
        mut self,
        method: String,
        path: String,
        handler_name: String,
        description: String = "",
    ) raises:
        """Register a route for the introspection API."""
        var info = RouteInfo(method=method, path=path, handler_name=handler_name, description=description)
        _ = self.routes.append(info.to_py())
        _ = self.route_names.__setitem__(PythonObject(path), value=PythonObject(handler_name))

    def list_routes_json(self) raises -> PythonObject:
        """Return routes as a Python list of dicts (ready for JSON)."""
        return self.routes

    def get_route_count(self) raises -> Int:
        """Return number of registered routes."""
        return len(self.routes)

    # ── Request logging ─────────────────────────────────────────────

    def log_request(
        mut self,
        method: String,
        path: String,
        status: Int,
        duration_ms: Float64,
        middleware_names: PythonObject,
    ) raises:
        """Record a completed HTTP request/response pair."""
        var entry = Python.dict()
        _ = entry.__setitem__("method", value=PythonObject(method))
        _ = entry.__setitem__("path", value=PythonObject(path))
        _ = entry.__setitem__("status", value=Python.int(status))
        _ = entry.__setitem__("duration_ms", value=Python.float(duration_ms))
        # ISO timestamp via Python
        var _ts = Python.evaluate(
            "lambda: __import__('datetime').datetime.now().isoformat()"
        )()
        _ = entry.__setitem__("timestamp", value=_ts)
        _ = entry.__setitem__("middleware_chain", value=middleware_names)
        _ = self.request_logs.append(entry)

        # Prune old logs
        var _pop = Python.evaluate("lambda lst: lst.pop(0) if len(lst) > 0 else None")
        while len(self.request_logs) > self.var_max_logs:
            _ = _pop(self.request_logs)

    def get_request_logs_json(self) raises -> PythonObject:
        """Return recent request logs as a Python list of dicts."""
        return self.request_logs

    def get_request_log_count(self) raises -> Int:
        """Return number of logged requests."""
        return len(self.request_logs)

    # ── ORM profiling ───────────────────────────────────────────────

    def enable_orm_profiling(mut self, mut engine: Engine) raises:
        """Enable ORM query profiling on *engine*.

        Attaches a profiler sink to *engine*: while active, every SQL
        statement executed through *engine* (DDL, save, find, count)
        is timed automatically and appended to this DevTools' ORM log.
        Call ``engine.disable_profiling()`` to fully stop recording.
        """
        var info = Python.dict()
        _ = info.__setitem__("active", value=Python.int(1))
        _ = info.__setitem__("logs", value=self.orm_logs)
        engine.enable_profiling(info)
        self.orm_engine = info

    def disable_orm_profiling(mut self) raises:
        """Disable ORM query profiling and clear recorded metadata.

        Note: detaches from the DevTools side; the Engine's profiler
        keeps recording until ``engine.disable_profiling()`` is called.
        """
        self.orm_engine = Python.evaluate("lambda: None")()

    def log_orm_query(
        mut self,
        sql: String,
        params: PythonObject,
        duration_ms: Float64,
        row_count: Int,
    ) raises:
        """Record an ORM query execution."""
        var entry = Python.dict()
        _ = entry.__setitem__("sql", value=PythonObject(sql))
        _ = entry.__setitem__("params", value=params)
        _ = entry.__setitem__("duration_ms", value=Python.float(duration_ms))
        _ = entry.__setitem__("row_count", value=Python.int(row_count))
        var _ts = Python.evaluate(
            "lambda: __import__('datetime').datetime.now().isoformat()"
        )()
        _ = entry.__setitem__("timestamp", value=_ts)
        _ = self.orm_logs.append(entry)

        # Prune old logs
        var _pop = Python.evaluate("lambda lst: lst.pop(0) if len(lst) > 0 else None")
        while len(self.orm_logs) > self.var_max_logs:
            _ = _pop(self.orm_logs)

    def get_orm_logs_json(self) raises -> PythonObject:
        """Return recent ORM query logs as a Python list of dicts."""
        return self.orm_logs

    def get_orm_log_count(self) raises -> Int:
        """Return number of logged ORM queries."""
        return len(self.orm_logs)

    # ── Middleware timeline ──────────────────────────────────────────

    def log_middleware_timeline(
        mut self,
        entries: PythonObject,
    ) raises:
        """Record middleware execution timeline for a request.

        ``entries`` is a Python list of dicts with name, start_ms, end_ms.
        """
        _ = self.mid_history.append(entries)
        var _pop = Python.evaluate("lambda lst: lst.pop(0) if len(lst) > 0 else None")
        while len(self.mid_history) > self.var_max_logs:
            _ = _pop(self.mid_history)

    def get_middleware_stats_json(self) raises -> PythonObject:
        """Compute aggregate middleware timing statistics.

        Returns a Python list of dicts: avg_ms, min_ms, max_ms, count per middleware.
        """
        var stats = Python.dict()
        var _sf = Python.evaluate("lambda d,k,v: d.setdefault(k,[])")

        for i in range(len(self.mid_history)):
            var timeline = self.mid_history[i]
            for j in range(len(timeline)):
                var entry = timeline[j]
                var name = entry["name"]
                var dur = Float64(py=Python.float(entry["duration_ms"]))
                var _ = _sf(stats, name, Python.list())
                _ = stats[name].append(Python.float(dur))

        var result = Python.list()
        var keys = Python.evaluate("lambda d: list(d.keys())")(stats)
        for i in range(len(keys)):
            var name = keys[i]
            var durations = stats[name]
            var n = len(durations)
            var total = 0.0
            var min_val = 999999.0
            var max_val = 0.0
            for j in range(n):
                var d = Float64(py=Python.float(durations[j]))
                total += d
                if d < min_val:
                    min_val = d
                if d > max_val:
                    max_val = d
            var item = Python.dict()
            _ = item.__setitem__("name", value=name)
            _ = item.__setitem__("count", value=Python.int(n))
            _ = item.__setitem__("avg_ms", value=Python.float(total / Float64(n)))
            _ = item.__setitem__("min_ms", value=Python.float(min_val))
            _ = item.__setitem__("max_ms", value=Python.float(max_val))
            _ = result.append(item)

        return result

    # ── Utility ──────────────────────────────────────────────────────

    def set_max_logs(mut self, n: Int) raises:
        """Set maximum number of log entries to retain."""
        self.var_max_logs = n

    def clear_logs(mut self) raises:
        """Clear all recorded logs."""
        self.request_logs = Python.list()
        self.orm_logs = Python.list()
        self.mid_history = Python.list()

    def status_json(self) raises -> PythonObject:
        """Return a high-level status dict for the dev dashboard."""
        var status = Python.dict()
        _ = status.__setitem__("routes_count", value=Python.int(self.get_route_count()))
        _ = status.__setitem__("request_logs_count", value=Python.int(self.get_request_log_count()))
        _ = status.__setitem__("orm_logs_count", value=Python.int(self.get_orm_log_count()))
        _ = status.__setitem__("middleware_timelines_count", value=Python.int(len(self.mid_history)))
        # Check if ORM profiling is active
        var _is_active = Python.evaluate(
            "lambda e: int(e is not None)"
        )(self.orm_engine)
        _ = status.__setitem__("orm_profiling_active", value=Python.int(Int(py=Python.int(_is_active))),
        )
        return status
