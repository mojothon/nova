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
- :mod:`nova.observability.sampler` — sampling policy configuration
  (``TraceSampler``: always / never / ratio + env convenience).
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

Public API surface only — the low-level ``metrics_*``/``health_*``/
``trace_*`` primitives live in their respective sub-modules
(``nova.observability.metrics`` etc.) and are imported from there
directly.
"""

from nova.observability.metrics import MetricsMiddleware
from nova.observability.health import (
    HealthRegistry,
    liveness_handler,
    readiness_handler,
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
)
from nova.observability.sampler import (
    TraceSampler,
    sampler_decide,
    sampler_ratio_sample,
    sampler_from_env,
    SAMPLER_ALWAYS,
    SAMPLER_NEVER,
    SAMPLER_RATIO,
)
from nova.observability.otlp import (
    OtlpExporter,
    otlp_export_now,
)
