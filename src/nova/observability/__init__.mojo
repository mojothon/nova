"""Nova Observability — Prometheus metrics, health checks, structured logs.

Mirrors the Spring Boot Actuator + Micrometer pattern: production
readiness out of the box.

Sub-modules:

- :mod:`nova.observability.metrics` — Prometheus-compatible counters,
  gauges, histograms and ``/metrics`` text export.
- :mod:`nova.observability.health` — ``/health`` liveness and
  ``/ready`` readiness endpoints with pluggable checks.
- :mod:`nova.observability.logger` — NDJSON structured logging.
- :mod:`nova.observability.trace` — W3C TraceContext (traceparent +
  tracestate), span store, TraceMiddleware.
- :mod:`nova.observability.otlp` — Zero-SDK OTLP/HTTP exporter for
  standard observability backends (OpenTelemetry Collector / Tempo /
  Jaeger).

Quick start (all three wired at once via ``app``)::

    var app = Nova()

    # Prometheus metrics on GET /metrics (middleware auto-collects)
    app.enable_metrics()

    # Health endpoints on GET /health and GET /ready
    app.health()

    # Ad-hoc structured log
    from nova.observability.logger import log_info
    log_info("app booted")
"""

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
    log_debug,
    log_info,
    log_warn,
    log_error,
    log_configure_file,
    log_close_file,
    fields_of,
    fields_of_str,
    fields_of_str_str,
    LOG_LEVEL_DEBUG,
    LOG_LEVEL_INFO,
    LOG_LEVEL_WARN,
    LOG_LEVEL_ERROR,
)
from nova.observability.trace import (
    TraceContext,
    TraceState,
    TraceStateEntry,
    TraceMiddleware,
    trace_parse_traceparent,
    trace_build_traceparent,
    trace_parse_tracestate,
    trace_build_tracestate,
    trace_state_upsert,
    trace_state_remove,
    trace_span_start,
    trace_span_end,
    trace_export_ndjson,
    trace_reset,
)
from nova.observability.otlp import (
    OtlpExporter,
    otlp_export_now,
)
