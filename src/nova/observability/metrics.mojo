"""Prometheus-compatible metrics for Nova.

In-memory metrics registry with Prometheus text-format export.

The registry is Mojo (:mod:`nova.observability.registry`): one cell per
process, whose address ``MetricsMiddleware`` carries in its own config, so
requests are counted without touching CPython at all.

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

from std.collections import List, Optional
from std.memory import Pointer
from std.time import perf_counter_ns
from nova.http import Response

from nova.core.request import NovaRequest
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.middlewares.configs import MetricsConfig, middleware_config_metrics
from nova.observability.registry import (
    MetricsRegistry,
    registry_from_config,
    registry_global,
    registry_raw,
)

comptime _M_REQUESTS = "nova_http_requests_total"
comptime _M_ACTIVE = "nova_http_active_connections"
comptime _M_DURATION = "nova_http_request_duration_seconds"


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
# The registry
# ══════════════════════════════════════════════════════════════════════════════


def metrics_cache_hotpath() raises:
    """Retained for compatibility: there are no Python lambdas left to cache.

    This used to pre-compile the lambdas the per-request path called through
    CPython (``_nova_m_obs_fast`` and friends) so those calls did not
    recompile them ~68 times a request.  The registry is Mojo now and
    ``install()`` resolves everything at start-up, so this is a no-op — it
    stays because it was part of the documented start-up ritual.
    """
    pass


def _registry() raises -> Pointer[MetricsRegistry, MutUntrackedOrigin]:
    """The process-wide registry (see :func:`registry_global`)."""
    return registry_global()


def _default_buckets() -> List[String]:
    """Prometheus' default histogram boundaries, as text."""
    var out = List[String]()
    out.append("0.005")
    out.append("0.01")
    out.append("0.025")
    out.append("0.05")
    out.append("0.1")
    out.append("0.25")
    out.append("0.5")
    out.append("1")
    out.append("2.5")
    out.append("5")
    out.append("10")
    return out^


# ══════════════════════════════════════════════════════════════════════════════
# Metric registration
# ══════════════════════════════════════════════════════════════════════════════


def metrics_counter(name: String, help: String) raises:
    """Register a monotonically increasing counter metric."""
    var reg = _registry()
    _ = reg[].slot(name, "counter", help)


def metrics_gauge(name: String, help: String) raises:
    """Register a settable gauge metric."""
    var reg = _registry()
    _ = reg[].slot(name, "gauge", help)


def metrics_histogram(name: String, help: String, buckets: List[String] = List[String]()) raises:
    """Register a histogram metric with the given bucket boundaries.

    When *buckets* is empty, the Prometheus default buckets are used:
    .005, .01, .025, .05, .1, .25, .5, 1, 2.5, 5, 10.

    Boundaries stay text: the exposition format echoes them into ``le="…"``,
    so what you register is what ``/metrics`` prints.  Re-registering a
    histogram clears its counts.
    """
    var boundaries = buckets.copy()
    if len(boundaries) == 0:
        boundaries = _default_buckets()
    var reg = _registry()
    reg[].set_buckets(name, boundaries^, help)


# ══════════════════════════════════════════════════════════════════════════════
# Metric updates
# ══════════════════════════════════════════════════════════════════════════════


def metrics_inc(name: String, delta: Int = 1) raises:
    """Increment a counter (or any numeric metric) by *delta*."""
    var reg = _registry()
    reg[].inc(name, delta)


def metrics_set(name: String, value: Float64) raises:
    """Set a gauge to *value*."""
    var reg = _registry()
    reg[].assign(name, value)


def metrics_gauge_add(name: String, delta: Float64) raises:
    """Add *delta* to a gauge (works for inc/dec via ±1)."""
    var reg = _registry()
    reg[].gauge_add(name, delta)


def metrics_observe(name: String, value: Float64) raises:
    """Observe *value* into a histogram (buckets + sum + count)."""
    var reg = _registry()
    reg[].observe(name, value)


def metrics_reset() raises:
    """Remove all metrics (mainly for tests)."""
    var reg = _registry()
    reg[].reset()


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
    var reg = _registry()
    return reg[].render()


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

        # The config travels with the handler instead of through ``sys``, so
        # two metrics mounts in one process cannot fight over one slot.

        # Metrics are shared process state, not settings: every mount carries
        # the address of the same cell, so two apps in one process still add
        # to the same counters — and the request path never has to ask
        # ``sys`` where the registry is.
        var cell = registry_global()
        var config = MetricsConfig(self.exclude_path)
        config.reg = Optional(registry_raw(cell))

        return MiddlewareHandler(
            _metrics_mw_fn, middleware_config_metrics(config^)
        )


def _metrics_mw_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Middleware function: record latency + count around ``pipeline``.

    The registry travels with the handler, so nothing on this path calls into
    CPython — counting a request no longer needs GIL ownership, and costs a
    handful of Dict lookups instead of the old ~6-68 bridge calls.
    """
    var config = pipeline.cfg().value()[].metrics.copy()
    var exclude_path = config.exclude_path

    # The address travels in the config; reaching for ``sys`` here would put
    # Python back on every request, so the fallback is only for a handler
    # built by hand without one.
    var reg = (
        registry_from_config(config.reg.value())
        if config.reg
        else registry_global()
    )

    # Skip the metrics endpoint itself.
    var req_path = String(req.url)
    if req_path == exclude_path:
        return pipeline.next(req^)

    var start_ns = perf_counter_ns()
    reg[].gauge_add(_M_ACTIVE, 1.0)

    try:
        var resp = pipeline.next(req^)
        var elapsed = Float64(perf_counter_ns() - start_ns) / 1_000_000_000.0
        reg[].observe(_M_DURATION, elapsed)
        reg[].gauge_add(_M_ACTIVE, -1.0)
        reg[].inc(_M_REQUESTS, 1)
        return resp^
    except e:
        var elapsed_err = Float64(perf_counter_ns() - start_ns) / 1_000_000_000.0
        reg[].observe(_M_DURATION, elapsed_err)
        reg[].gauge_add(_M_ACTIVE, -1.0)
        reg[].inc(_M_REQUESTS, 1)
        raise Error(String(e))
