"""Prometheus-compatible metrics for Nova.

In-memory metrics registry with Prometheus text-format export.
Backed by a Python dict (``sys._nova_metrics``) so all workers and
the event loop share the same counters — the same pattern used by
the DI container and MCP state.

Supported metric types:

- **Counter** — monotonically increasing (``metrics_counter`` /
  ``metrics_inc``). Rendered as a plain scalar.
- **Gauge** — settable value (``metrics_gauge`` / ``metrics_set`` /
  ``metrics_gauge_add``). Rendered as a plain scalar.
- **Histogram** — observes a Float64 and counts into configured
  buckets (``metrics_histogram`` / ``metrics_observe``). Rendered
  with ``_bucket``/``_sum``/``_count`` series per Prometheus spec.

Usage::

    from nova.observability.metrics import (
        metrics_counter, metrics_inc,
        metrics_gauge, metrics_set, metrics_gauge_add,
        metrics_histogram, metrics_observe,
        metrics_render, metrics_reset,
        MetricsMiddleware,
    )

    metrics_counter("http_requests_total", "Total HTTP requests")
    metrics_histogram("http_request_duration_seconds",
                      "Request latency", buckets)
    metrics_gauge("active_connections", "In-flight requests")

    # Inside a handler:
    metrics_inc("http_requests_total")

    # Prometheus text format for the /metrics endpoint:
    var body = metrics_render()
"""

from std.collections import List
from std.python import Python, PythonObject
from std.time import perf_counter_ns
from nova.http import Response

from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.middlewares._config import _mw_config_get, _mw_config_store, _next_id


# ══════════════════════════════════════════════════════════════════════════════
# /metrics route handler
# ══════════════════════════════════════════════════════════════════════════════


def metrics_handler(req: NovaRequest) raises -> Response:
    """GET /metrics — expose all metrics in Prometheus text format.

    Use with ``app.get("/metrics", metrics_handler)``.  The
    ``MetricsMiddleware`` (or ``app.enable_metrics()``) excludes this
    path from self-collection to avoid feedback loops.
    """
    var body = metrics_render()
    var resp = Response(
        status=200,
        body=_string_to_bytes(body),
    )
    resp.headers.set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
    return resp^


def _string_to_bytes(s: String) raises -> List[UInt8]:
    """Copy a ``String``'s bytes into ``List[UInt8]``."""
    var n = s.byte_length()
    var out = List[UInt8]()
    if n == 0:
        return out^
    out.resize(n, UInt8(0))
    var src = s.as_bytes()
    for i in range(n):
        out[i] = src[i]
    return out^


# ══════════════════════════════════════════════════════════════════════════════
# Python-backed metrics store
# ══════════════════════════════════════════════════════════════════════════════


def _metrics_store() raises -> PythonObject:
    """Get or create the metrics store in ``sys._nova_metrics``."""
    var sys = Python.import_module("sys")
    var has_it = Python.evaluate("lambda s: int(hasattr(s, '_nova_metrics'))")(sys)
    if Int(py=has_it) == 0:
        Python.evaluate("lambda s: setattr(s, '_nova_metrics', {})")(sys)
    return Python.evaluate("lambda s: s._nova_metrics")(sys)


def metrics_cache_hotpath() raises:
    """Pre-compile the Python lambdas used on the per-request metrics path.

    ``_entry``, ``metrics_inc``, ``metrics_gauge_add`` and
    ``metrics_observe`` recompile lambdas via ``Python.evaluate`` on
    every call, which dominates request latency under load (the metrics
    middleware runs on every request).  Caching the compiled callables
    on the ``sys`` module eliminates that recompilation.

    Must be called once at startup (e.g. from ``main()`` after metrics
    are enabled).
    """
    var sys = Python.import_module("sys")
    sys._nova_m_keys = Python.evaluate("lambda d: list(d.keys())")
    sys._nova_m_get = Python.evaluate("lambda d,k: d[k]")
    sys._nova_m_has = Python.evaluate("lambda d,k: int(k in d)")
    sys._nova_m_set = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")
    sys._nova_m_inc = Python.evaluate(
        "lambda e, d: e.__setitem__('value', e['value'] + d)"
    )
    sys._nova_m_gauge_add = Python.evaluate(
        "lambda e, d: e.__setitem__('value', e['value'] + d)"
    )
    sys._nova_m_obs_sum = Python.evaluate(
        "lambda e, v: e.__setitem__('sum', e['sum'] + v)"
    )
    sys._nova_m_obs_cnt = Python.evaluate(
        "lambda e: e.__setitem__('count', e['count'] + 1)"
    )
    sys._nova_m_len = Python.evaluate("lambda l: len(l)")
    sys._nova_m_float = Python.evaluate("lambda l, i: float(l[i])")
    sys._nova_m_le = Python.evaluate("lambda b, v: int(v <= b)")
    sys._nova_m_bucket_inc = Python.evaluate(
        "lambda l, i: l.__setitem__(i, l[i] + 1)"
    )
    sys._nova_m_inf_inc = Python.evaluate(
        "lambda l: l.__setitem__(len(l) - 1, l[len(l) - 1] + 1)"
    )
    # Single-call histogram update for the middleware hot path.  One
    # Python call replaces the ~35-call loop in ``metrics_observe``
    # (sum + count + bucket walk + +Inf bucket).
    #
    # NOTE: ``__setitem__`` returns ``None`` (falsy), so the ``or``
    # chain evaluates every step — a ``(a, b) or ...`` tuple would be
    # truthy and short-circuit, silently dropping the bucket updates.
    # Bucket semantics match ``metrics_observe``: increment bucket i
    # when ``value <= bound`` (le = "less than or equal to bound").
    sys._nova_m_obs_fast = Python.evaluate(
        "lambda e, v: e.__setitem__('sum', e['sum'] + v) or "
        "e.__setitem__('count', e['count'] + 1) or "
        "e['counts'].__setitem__(len(e['counts']) - 1, "
        "e['counts'][len(e['counts']) - 1] + 1) or "
        "[e['counts'].__setitem__(i, e['counts'][i] + 1) "
        "for i in range(len(e['buckets'])) "
        "if v <= float(e['buckets'][i])]"
    )


def _m_keys_fn() raises -> PythonObject:
    return Python.import_module("sys")._nova_m_keys


def _m_get_fn() raises -> PythonObject:
    return Python.import_module("sys")._nova_m_get


def _m_has_fn() raises -> PythonObject:
    return Python.import_module("sys")._nova_m_has


def _m_set_fn() raises -> PythonObject:
    return Python.import_module("sys")._nova_m_set


def _metrics_cache_entries() raises:
    """Cache the three middleware metric entry dicts on ``sys``.

    Called once from ``MetricsMiddleware.install()``.  The per-request
    middleware hot path then updates these pre-resolved entries directly,
    avoiding ``_entry()`` (which re-looks-up the store dict and re-imports
    ``sys`` ~5 times per metric update — ~68 Python bridge calls per
    request before this cache).
    """
    var sys_mod = Python.import_module("sys")
    # Self-contained: ensure the fast-path lambdas exist even when
    # metrics_cache_hotpath() was not called first (e.g. tests).
    var has_fast = Python.evaluate(
        "lambda s: int(hasattr(s, '_nova_m_obs_fast'))"
    )(sys_mod)
    if Int(py=has_fast) == 0:
        # Reuse the single-call histogram updater (mirrors the lambda
        # installed by metrics_cache_hotpath).  ``__setitem__`` returns
        # None so the ``or`` chain evaluates every step; bucket
        # semantics match ``metrics_observe`` (increment when
        # ``value <= bound``).
        sys_mod._nova_m_obs_fast = Python.evaluate(
            "lambda e, v: e.__setitem__('sum', e['sum'] + v) or "
            "e.__setitem__('count', e['count'] + 1) or "
            "e['counts'].__setitem__(len(e['counts']) - 1, "
            "e['counts'][len(e['counts']) - 1] + 1) or "
            "[e['counts'].__setitem__(i, e['counts'][i] + 1) "
            "for i in range(len(e['buckets'])) "
            "if v <= float(e['buckets'][i])]"
        )
        var set_gauge = Python.evaluate(
            "lambda e, d: e.__setitem__('value', e['value'] + d)"
        )
        var inc_cnt = Python.evaluate(
            "lambda e, d: e.__setitem__('value', e['value'] + d)"
        )
        sys_mod._nova_m_gauge_add = set_gauge
        sys_mod._nova_m_inc = inc_cnt
        var get = Python.evaluate("lambda d, k: d[k]")
        sys_mod._nova_m_get = get
    var store = sys_mod._nova_metrics
    var get_fn = sys_mod._nova_m_get
    sys_mod._nova_m_ent_req = get_fn(
        store, PythonObject("nova_http_requests_total")
    )
    sys_mod._nova_m_ent_act = get_fn(
        store, PythonObject("nova_http_active_connections")
    )
    sys_mod._nova_m_ent_dur = get_fn(
        store, PythonObject("nova_http_request_duration_seconds")
    )


def _set_dict(entry: PythonObject, key: String, value: PythonObject) raises:
    """``entry[key] = value`` via Python (Mojo 1.0b2 has no generic
    ``__setitem__`` on PythonObject without ``value=`` keyword)."""
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        entry, PythonObject(key), value
    )


def _ensure_hotpath() raises:
    """Install the cached lambdas on first use.

    ``MetricsMiddleware.install()`` calls ``metrics_cache_hotpath()`` at
    startup, but direct API users (e.g. tests calling ``metrics_inc``
    without a running app) never hit that path.  ``_entry`` funnels all
    metric writes, so a cheap hasattr guard here keeps the public API
    self-initializing while the middleware hot path stays zero-cost.
    """
    var sys = Python.import_module("sys")
    var has_it = Python.evaluate("lambda s: int(hasattr(s, '_nova_m_has'))")(sys)
    if Int(py=has_it) == 0:
        metrics_cache_hotpath()


def _entry(name: String, type_name: String, help: String) raises -> PythonObject:
    """Return (creating if needed) the metric entry dict for *name*."""
    _ensure_hotpath()
    var store = _metrics_store()
    var has_fn = _m_has_fn()
    var set_fn = _m_set_fn()
    var get_fn = _m_get_fn()
    var has_name = has_fn(store, PythonObject(name))
    if Int(py=has_name) == 0:
        var entry = Python.dict()
        _set_dict(entry, "type", PythonObject(type_name))
        _set_dict(entry, "help", PythonObject(help))
        _set_dict(entry, "value", Python.int(0))
        _set_dict(entry, "buckets", Python.list())
        _set_dict(entry, "counts", Python.list())
        _set_dict(entry, "count", Python.int(0))
        _set_dict(entry, "sum", Python.float(0.0))
        _ = set_fn(store, PythonObject(name), entry)
        return entry
    return get_fn(store, PythonObject(name))


# ══════════════════════════════════════════════════════════════════════════════
# Metric registration
# ══════════════════════════════════════════════════════════════════════════════


def metrics_counter(name: String, help: String) raises:
    """Register a monotonically increasing counter metric."""
    _ = _entry(name, "counter", help)


def metrics_gauge(name: String, help: String) raises:
    """Register a settable gauge metric."""
    _ = _entry(name, "gauge", help)


def metrics_histogram(name: String, help: String, buckets: List[String] = List[String]()) raises:
    """Register a histogram metric with the given bucket boundaries.

    When *buckets* is empty, the Prometheus default buckets are used:
    .005, .01, .025, .05, .1, .25, .5, 1, 2.5, 5, 10.
    """
    var entry = _entry(name, "histogram", help)
    if len(buckets) == 0:
        var defaults = Python.list()
        var default_strs = List[String]()
        default_strs.append("0.005")
        default_strs.append("0.01")
        default_strs.append("0.025")
        default_strs.append("0.05")
        default_strs.append("0.1")
        default_strs.append("0.25")
        default_strs.append("0.5")
        default_strs.append("1")
        default_strs.append("2.5")
        default_strs.append("5")
        default_strs.append("10")
        for i in range(len(default_strs)):
            defaults.append(PythonObject(default_strs[i]))
        _set_dict(entry, "buckets", defaults)
    else:
        var py_buckets = Python.list()
        for i in range(len(buckets)):
            py_buckets.append(PythonObject(buckets[i]))
        _set_dict(entry, "buckets", py_buckets)

    # counts has one slot per bucket + the implicit +Inf slot.
    var counts = Python.list()
    var n_buckets = len(buckets) if len(buckets) > 0 else 11
    for _ in range(n_buckets + 1):
        counts.append(Python.int(0))
    _set_dict(entry, "counts", counts)


# ══════════════════════════════════════════════════════════════════════════════
# Metric updates
# ══════════════════════════════════════════════════════════════════════════════


def metrics_inc(name: String, delta: Int = 1) raises:
    """Increment a counter (or any numeric metric) by *delta*."""
    var entry = _entry(name, "counter", "")
    _ = Python.import_module("sys")._nova_m_inc(entry, Python.int(delta))


def metrics_set(name: String, value: Float64) raises:
    """Set a gauge to *value*."""
    var entry = _entry(name, "gauge", "")
    _ = Python.evaluate("lambda e, v: e.__setitem__('value', v)")(
        entry, Python.float(value)
    )


def metrics_gauge_add(name: String, delta: Float64) raises:
    """Add *delta* to a gauge (works for inc/dec via ±1)."""
    var entry = _entry(name, "gauge", "")
    _ = Python.import_module("sys")._nova_m_gauge_add(
        entry, Python.float(delta)
    )


def metrics_observe(name: String, value: Float64) raises:
    """Observe *value* into a histogram (buckets + sum + count)."""
    var entry = _entry(name, "histogram", "")
    var sys = Python.import_module("sys")
    var bucket_vals = sys._nova_m_get(entry, PythonObject("buckets"))
    var counts = sys._nova_m_get(entry, PythonObject("counts"))
    var n_buckets = Int(py=Python.int(sys._nova_m_len(bucket_vals)))

    # Accumulate sum + total count.
    _ = sys._nova_m_obs_sum(entry, Python.float(value))
    _ = sys._nova_m_obs_cnt(entry)

    # Increment every bucket whose upper bound >= value.
    for i in range(n_buckets):
        var bound = sys._nova_m_float(bucket_vals, Python.int(i))
        var cmp_ge = sys._nova_m_le(bound, Python.float(value))
        if Int(py=cmp_ge) == 1:
            _ = sys._nova_m_bucket_inc(counts, Python.int(i))
    # +Inf bucket always increments.
    _ = sys._nova_m_inf_inc(counts)


def metrics_reset() raises:
    """Remove all metrics (mainly for tests)."""
    var sys = Python.import_module("sys")
    var has_it = Python.evaluate("lambda s: int(hasattr(s, '_nova_metrics'))")(sys)
    if Int(py=has_it) == 1:
        Python.evaluate("lambda s: setattr(s, '_nova_metrics', {})")(sys)


# ══════════════════════════════════════════════════════════════════════════════
# Prometheus text-format export
# ══════════════════════════════════════════════════════════════════════════════


def metrics_render() raises -> String:
    """Render all metrics in Prometheus text exposition format.

    Example output::

        # HELP http_requests_total Total HTTP requests
        # TYPE http_requests_total counter
        http_requests_total 42
        # HELP http_request_duration_seconds Request latency
        # TYPE http_request_duration_seconds histogram
        http_request_duration_seconds_bucket{le="0.005"} 3
        http_request_duration_seconds_bucket{le="+Inf"} 42
        http_request_duration_seconds_sum 1.234
        http_request_duration_seconds_count 42
    """
    var store = _metrics_store()
    var keys = Python.evaluate("lambda d: list(d.keys())")(store)
    var n_keys = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(keys)))
    var out = String("")

    for i in range(n_keys):
        var name = String(Python.evaluate("lambda l, i: l[i]")(keys, Python.int(i)))
        var entry = Python.evaluate("lambda d, k: d[k]")(store, PythonObject(name))
        var type_name = String(Python.evaluate("lambda e: e['type']")(entry))
        var help_text = String(Python.evaluate("lambda e: e['help']")(entry))

        out += "# HELP " + name + " " + help_text + "\n"
        out += "# TYPE " + name + " " + type_name + "\n"

        if type_name == "histogram":
            var buckets = Python.evaluate("lambda e: e['buckets']")(entry)
            var counts = Python.evaluate("lambda e: e['counts']")(entry)
            var n_buckets = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(buckets)))
            for j in range(n_buckets):
                var bound = String(Python.evaluate("lambda l, j: l[j]")(buckets, Python.int(j)))
                var cnt = Int(py=Python.int(Python.evaluate("lambda l, j: l[j]")(counts, Python.int(j))))
                out += name + "_bucket{le=\"" + bound + "\"} " + String(cnt) + "\n"
            var inf_cnt = Int(py=Python.int(Python.evaluate("lambda l: l[len(l)-1]")(counts)))
            out += name + "_bucket{le=\"+Inf\"} " + String(inf_cnt) + "\n"
            var sum_val = String(Python.evaluate("lambda e: str(e['sum'])")(entry))
            out += name + "_sum " + sum_val + "\n"
            var total = Int(py=Python.int(Python.evaluate("lambda e: e['count']")(entry)))
            out += name + "_count " + String(total) + "\n"
        else:
            var val = String(Python.evaluate("lambda e: str(e['value'])")(entry))
            out += name + " " + val + "\n"

    return out^


# ══════════════════════════════════════════════════════════════════════════════
# MetricsMiddleware — automatic per-request metrics
# ══════════════════════════════════════════════════════════════════════════════


struct MetricsMiddleware(Movable, Copyable):
    """Collects request count, active connections, and latency histogram.

    Registers three metrics on ``install()``:

    - ``nova_http_requests_total`` (counter)
    - ``nova_http_active_connections`` (gauge)
    - ``nova_http_request_duration_seconds`` (histogram)

    The metrics endpoint path (default ``/metrics``) is excluded from
    counting to avoid feedback loops.

    Usage::

        var mm = MetricsMiddleware()
        app.add_middleware(mm.install()^)
    """

    var exclude_path: String

    def __init__(out self, exclude_path: String = "/metrics"):
        self.exclude_path = exclude_path

    def install(mut self) raises -> MiddlewareHandler:
        """Register the metrics and return a ``MiddlewareHandler``."""
        metrics_counter(
            "nova_http_requests_total",
            "Total HTTP requests processed by Nova",
        )
        metrics_gauge(
            "nova_http_active_connections",
            "In-flight HTTP requests",
        )
        metrics_histogram(
            "nova_http_request_duration_seconds",
            "HTTP request latency in seconds",
        )

        # One config dict per instance, keyed by the id the pipeline reports
        # for the middleware now running — two metrics mounts in one process
        # no longer fight over a single slot.
        var key = "metrics_" + String(_next_id())
        var config = Python.dict()
        _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
            config, PythonObject("exclude_path"), PythonObject(self.exclude_path)
        )
        _mw_config_store(key, config)

        # Cache the three metric entry dicts so the per-request hot
        # path skips the store lookups in ``_entry()`` entirely.
        _metrics_cache_entries()

        return MiddlewareHandler(_metrics_mw_fn, key)


def _metrics_mw_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Middleware function: record latency + count around ``pipeline``.

    Hot path: the three metric entries are pre-resolved by
    ``_metrics_cache_entries()`` (invoked from ``install()``), so the
    per-request update path is ~6 Python bridge calls instead of ~68.
    """
    var config = _mw_config_get(pipeline.current_config_key())
    var exclude_path = String(config["exclude_path"])
    # NOTE: 下面的 sys_mod 是「每个中间件实例一份配置」重构的**残留**:埋点入口
    # 还挂在 sys 上(改成 config 前的形态)。等这一轮重构把埋点也搬过去,这行就
    # 会消失;先留着是因为删了它就编译不过(下半个函数还在用它)。
    var sys_mod = Python.import_module("sys")

    # Skip the metrics endpoint itself.
    var req_path = String(req.url)
    if req_path == exclude_path:
        return pipeline.next(req^)

    var start_ns = perf_counter_ns()
    _ = sys_mod._nova_m_gauge_add(sys_mod._nova_m_ent_act, Python.float(1.0))

    try:
        var resp = pipeline.next(req^)
        var elapsed = Float64(perf_counter_ns() - start_ns) / 1_000_000_000.0
        _ = sys_mod._nova_m_obs_fast(sys_mod._nova_m_ent_dur, Python.float(elapsed))
        _ = sys_mod._nova_m_gauge_add(sys_mod._nova_m_ent_act, Python.float(-1.0))
        _ = sys_mod._nova_m_inc(sys_mod._nova_m_ent_req, Python.int(1))
        return resp^
    except e:
        var elapsed_err = Float64(perf_counter_ns() - start_ns) / 1_000_000_000.0
        _ = sys_mod._nova_m_obs_fast(sys_mod._nova_m_ent_dur, Python.float(elapsed_err))
        _ = sys_mod._nova_m_gauge_add(sys_mod._nova_m_ent_act, Python.float(-1.0))
        _ = sys_mod._nova_m_inc(sys_mod._nova_m_ent_req, Python.int(1))
        raise Error(String(e))
