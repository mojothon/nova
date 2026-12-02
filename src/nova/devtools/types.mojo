# ── DevTools — developer utilities for Nova applications ─────────────
# Provides JSON APIs for introspection: route listing, request logging,
# ORM query profiling, and middleware execution timeline.
#
# Usage::
#
#     from nova.devtools import DevTools
#     var dev = DevTools()
#     dev.register_routes(app)          # attach /__nova__/* endpoints
#     app.add_middleware(dev.install()) # record request logs + timeline
#     dev.enable_orm_profiling(engine)
#
# Exposed endpoints:
#
#     GET /__nova__/          → self-contained HTML dashboard (panel.mojo)
#     GET /__nova__/status    → high-level counters (JSON)
#     GET /__nova__/routes    → registered route list (JSON)
#     GET /__nova__/requests  → recent request logs (JSON)
#     GET /__nova__/orm       → recent ORM query logs (JSON)
#     GET /__nova__/middleware→ aggregate middleware timing stats (JSON)

from std.python import Python, PythonObject
from std.time import perf_counter_ns
from nova.core.datetime import now_local_isoformat_naive
from nova.http import Response
from nova.orm.engine import Engine
from nova.core.request import NovaRequest
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.http.responses import json as _json_response
from nova.app import Nova
from nova.devtools.panel import _dt_panel_handler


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
        self.orm_engine = PythonObject(None)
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
        _ = entry.__setitem__(
            "timestamp", value=PythonObject(now_local_isoformat_naive())
        )
        _ = entry.__setitem__("middleware_chain", value=middleware_names)
        _ = self.request_logs.append(entry)

        # Prune old logs
        # ``pop`` is a list method, so pruning is one call per drop instead
        # of a compile per prune — this runs on every logged request.
        while len(self.request_logs) > self.var_max_logs:
            _ = self.request_logs.pop(Python.int(0))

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
        self._sync_state()

    def disable_orm_profiling(mut self) raises:
        """Disable ORM query profiling and clear recorded metadata.

        Note: detaches from the DevTools side; the Engine's profiler
        keeps recording until ``engine.disable_profiling()`` is called.
        The flag is re-published so /__nova__/status stops reporting
        profiling as active — it reads the flag from the mounted state,
        not from this instance.
        """
        self.orm_engine = PythonObject(None)
        self._sync_state()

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
        _ = entry.__setitem__(
            "timestamp", value=PythonObject(now_local_isoformat_naive())
        )
        _ = self.orm_logs.append(entry)

        # Prune old logs
        while len(self.orm_logs) > self.var_max_logs:
            _ = self.orm_logs.pop(Python.int(0))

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
        while len(self.mid_history) > self.var_max_logs:
            _ = self.mid_history.pop(Python.int(0))

    def get_middleware_stats_json(self) raises -> PythonObject:
        """Compute aggregate middleware timing statistics.

        Returns a Python list of dicts: avg_ms, min_ms, max_ms, count per middleware.
        """
        return _compute_mw_stats(self.mid_history)

    # ── Mounting ─────────────────────────────────────────────────────

    def _mount_state(mut self) raises:
        """Store this DevTools' Python-backed collections in ``sys._nova_devtools``.

        Middleware and /__nova__/* handlers share the same Python objects
        through this module-level slot, so every append is visible to both
        sides. Idempotent: calling again re-points the slot at this
        instance's current collections.
        """
        var sys_mod = Python.import_module("sys")
        var state = Python.dict()
        _ = state.__setitem__("routes", value=self.routes)
        _ = state.__setitem__("request_logs", value=self.request_logs)
        _ = state.__setitem__("orm_logs", value=self.orm_logs)
        _ = state.__setitem__("mid_history", value=self.mid_history)
        _ = state.__setitem__("route_names", value=self.route_names)
        _ = state.__setitem__("orm_engine", value=self.orm_engine)
        _ = state.__setitem__("max_logs", value=Python.int(self.var_max_logs))
        sys_mod._nova_devtools = state

    def install(mut self) raises -> MiddlewareHandler:
        """Return a request-logging middleware backed by this DevTools.

        The middleware times every request passing through it, records
        method/path/status/duration plus its own timeline entry, and prunes
        to ``set_max_logs()``. Add to the app via ``app.add_middleware()``.
        """
        self._mount_state()
        return MiddlewareHandler(_devtools_mw)

    def register_routes(mut self, mut app: Nova) raises:
        """Attach the /__nova__/* endpoints to *app*.

        Serves the HTML dashboard at ``/__nova__/`` plus the JSON
        introspection endpoints (status / routes / requests / orm /
        middleware). Also mounts shared state (see ``_mount_state``);
        call ``app.add_middleware(dev.install())`` separately to enable
        request logging and middleware timing.
        """
        self._mount_state()
        app.get("/__nova__/", _dt_panel_handler)
        app.get("/__nova__/status", _dt_status_handler)
        app.get("/__nova__/routes", _dt_routes_handler)
        app.get("/__nova__/requests", _dt_requests_handler)
        app.get("/__nova__/orm", _dt_orm_handler)
        app.get("/__nova__/middleware", _dt_middleware_handler)

    # ── Utility ──────────────────────────────────────────────────────

    def set_max_logs(mut self, n: Int) raises:
        """Set maximum number of log entries to retain.

        The request-logging middleware prunes against the *mounted*
        ``max_logs``, so this has to reach the mounted copy as well —
        a smaller limit set after ``install()`` would otherwise only
        start biting once something else re-mounts the state.  Existing
        entries are trimmed right away so the new limit is visible
        immediately, not after the next request.
        """
        self.var_max_logs = n
        while len(self.request_logs) > n:
            _ = self.request_logs.pop(Python.int(0))
        while len(self.orm_logs) > n:
            _ = self.orm_logs.pop(Python.int(0))
        while len(self.mid_history) > n:
            _ = self.mid_history.pop(Python.int(0))
        self._sync_state()

    def clear_logs(mut self) raises:
        """Clear all recorded logs.

        ``clear_logs`` *replaces* the collections, so the mounted state
        must be re-published: the request-logging middleware appends to
        the objects it read from ``sys._nova_devtools``, and without the
        re-publish it would keep filling the old lists — invisible to
        this instance and to /__nova__/requests, i.e. the logs would
        silently stop being observable while still being recorded.
        """
        self.request_logs = Python.list()
        self.orm_logs = Python.list()
        self.mid_history = Python.list()
        self._sync_state()

    def _sync_state(mut self) raises:
        """Re-publish this instance's state — but only if it is mounted.

        ``_mount_state`` is what ``install()`` / ``register_routes()``
        use to share these Python collections with the middleware, and
        it is idempotent: it re-points ``sys._nova_devtools`` at this
        instance's *current* values.  The mutators above change exactly
        what that slot carries (which lists to append to, the prune
        limit, the profiling flag), so they have to go through the same
        path or the middleware keeps acting on a stale copy.  A mutator
        on a DevTools that was never installed must not publish state as
        a side effect, hence the guard.
        """
        var sys_mod = Python.import_module("sys")
        var _has = Python.import_module("builtins").hasattr(
            sys_mod, PythonObject("_nova_devtools")
        )
        if Int(py=Python.int(_has)) == 0:
            return
        self._mount_state()

    def status_json(self) raises -> PythonObject:
        """Return a high-level status dict for the dev dashboard."""
        var status = Python.dict()
        _ = status.__setitem__("routes_count", value=Python.int(self.get_route_count()))
        _ = status.__setitem__("request_logs_count", value=Python.int(self.get_request_log_count()))
        _ = status.__setitem__("orm_logs_count", value=Python.int(self.get_orm_log_count()))
        _ = status.__setitem__("middleware_timelines_count", value=Python.int(len(self.mid_history)))
        # Check if ORM profiling is active
        var _is_active = Python.import_module("builtins").int(
            Python.import_module("builtins").id(self.orm_engine)
            != Python.import_module("builtins").id(Python.none())
        )
        _ = status.__setitem__("orm_profiling_active", value=Python.int(Int(py=Python.int(_is_active))),
        )
        return status


# ── Module-level bridge for mounted state ──────────────────────────


def _dt_state() raises -> PythonObject:
    """Return the mounted DevTools state dict from ``sys._nova_devtools``."""
    var sys_mod = Python.import_module("sys")
    var _has = Python.import_module("builtins").hasattr(
        sys_mod, PythonObject("_nova_devtools")
    )
    if Int(py=Python.int(_has)) == 0:
        raise Error(
            "DevTools state not mounted: call DevTools.install() or "
            "DevTools.register_routes(app) first"
        )
    return sys_mod._nova_devtools


def _dt_json(obj: PythonObject) raises -> String:
    """Serialize a Python object to a JSON string."""
    var json_mod = Python.import_module("json")
    var b = Python.import_module("builtins")
    return String(json_mod.dumps(obj, ensure_ascii=False, default=b.str))


def _dt_make_status(st: PythonObject) raises -> PythonObject:
    """Build the /__nova__/status payload from mounted state."""
    var status = Python.dict()
    _ = status.__setitem__("routes_count", value=Python.int(len(st["routes"])))
    _ = status.__setitem__("request_logs_count", value=Python.int(len(st["request_logs"])))
    _ = status.__setitem__("orm_logs_count", value=Python.int(len(st["orm_logs"])))
    _ = status.__setitem__("middleware_timelines_count", value=Python.int(len(st["mid_history"])))
    var _is_active = Python.import_module("builtins").int(
        Python.import_module("builtins").id(st["orm_engine"])
        != Python.import_module("builtins").id(Python.none())
    )
    _ = status.__setitem__(
        "orm_profiling_active", value=Python.int(Int(py=Python.int(_is_active)))
    )
    return status


def _compute_mw_stats(mid_history: PythonObject) raises -> PythonObject:
    """Aggregate middleware timing statistics from recorded timelines."""
    var stats = Python.dict()

    for i in range(len(mid_history)):
        var timeline = mid_history[i]
        for j in range(len(timeline)):
            var entry = timeline[j]
            var name = entry["name"]
            var dur = Float64(py=Python.float(entry["duration_ms"]))
            _ = stats.setdefault(name, Python.list())
            _ = stats[name].append(Python.float(dur))

    var result = Python.list()
    var keys = Python.import_module("builtins").list(stats.keys())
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


# ── /__nova__/* JSON endpoint handlers ──────────────────────────────


def _dt_status_handler(req: NovaRequest) raises -> Response:
    var st = _dt_state()
    return _json_response(_dt_json(_dt_make_status(st)))


def _dt_routes_handler(req: NovaRequest) raises -> Response:
    var st = _dt_state()
    return _json_response(_dt_json(st["routes"]))


def _dt_requests_handler(req: NovaRequest) raises -> Response:
    var st = _dt_state()
    return _json_response(_dt_json(st["request_logs"]))


def _dt_orm_handler(req: NovaRequest) raises -> Response:
    var st = _dt_state()
    return _json_response(_dt_json(st["orm_logs"]))


def _dt_middleware_handler(req: NovaRequest) raises -> Response:
    var st = _dt_state()
    return _json_response(_dt_json(_compute_mw_stats(st["mid_history"])))


# ── Request-logging middleware ──────────────────────────────────────


def _devtools_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Record request method/path/status/duration and a timeline entry."""
    var method = req.method
    var path = req.url
    var start_ns = perf_counter_ns()
    var resp = pipeline.next(req^)
    var dur_ms = Float64(perf_counter_ns() - start_ns) / 1000000.0

    var st = _dt_state()
    var entry = Python.dict()
    _ = entry.__setitem__("method", value=PythonObject(method))
    _ = entry.__setitem__("path", value=PythonObject(path))
    _ = entry.__setitem__("status", value=Python.int(resp.status))
    _ = entry.__setitem__("duration_ms", value=Python.float(dur_ms))
    _ = entry.__setitem__(
        "timestamp", value=PythonObject(now_local_isoformat_naive())
    )
    _ = entry.__setitem__("middleware_chain", value=Python.int(len(pipeline.middlewares)))
    _ = st["request_logs"].append(entry)

    var tl = Python.list()
    var tl_entry = Python.dict()
    _ = tl_entry.__setitem__("name", value=PythonObject("devtools"))
    _ = tl_entry.__setitem__("start_ms", value=Python.float(0.0))
    _ = tl_entry.__setitem__("end_ms", value=Python.float(dur_ms))
    _ = tl_entry.__setitem__("duration_ms", value=Python.float(dur_ms))
    _ = tl.append(tl_entry)
    _ = st["mid_history"].append(tl)

    # Prune to max_logs
    var max_logs = Int(py=Python.int(st["max_logs"]))
    while len(st["request_logs"]) > max_logs:
        _ = st["request_logs"].pop(Python.int(0))
    while len(st["mid_history"]) > max_logs:
        _ = st["mid_history"].pop(Python.int(0))

    return resp^
