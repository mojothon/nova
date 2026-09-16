"""OpenTelemetry-style distributed tracing for Nova — package facade.

The implementation lives in four one-directional sub-modules
(store → context → span → export); this ``__init__`` re-exports the
public API and hosts ``TraceMiddleware`` (the only HTTP-coupled piece):

- :mod:`nova.observability.trace.store` — Python-backed span store,
  thread-local and low-level helpers.
- :mod:`nova.observability.trace.context` — W3C ``traceparent`` /
  ``tracestate`` parsing, serialization and the thread-local context.
- :mod:`nova.observability.trace.span` — span lifecycle.
- :mod:`nova.observability.trace.export` — NDJSON export and reset.

Zero-SDK W3C TraceContext implementation — the same philosophy as the
native-HTTP LLM providers: no opentelemetry-python dependency, just
correct wire behaviour plus a compact in-memory span store.

What you get:

- ``trace_parse_traceparent`` / ``trace_build_traceparent`` — W3C
  ``traceparent`` header parsing (``00-<32-hex-trace>-<16-hex-span>-<2-hex-flags>``)
  and generation, so traces propagate across services.
- ``trace_parse_tracestate`` / ``trace_build_tracestate`` — the
  ``tracestate`` half of W3C TraceContext: validated parse (32-member /
  512-char caps, ``simple-key`` / ``tenant@system`` keys, printable-ASCII
  values) and serialization for vendor-state propagation.
- ``trace_state_upsert`` / ``trace_state_remove`` — annotate the current
  request's tracestate from inside a handler; ``TraceMiddleware`` echoes
  it into the response header.
- ``trace_span_start`` / ``trace_span_end`` — nested span lifecycle.
  Spans are recorded in a shared store (``sys._nova_trace_spans``) so
  every worker and the event loop see the same trace.
- ``trace_export_ndjson`` — one JSON document per span per line, ready
  to pipe into the NDJSON structured logger or any OTLP-style collector.
- ``TraceMiddleware`` — creates a root span per HTTP request, parses an
  inbound ``traceparent`` (when present) so the request joins the
  caller's trace, adopts/echoes ``tracestate``, and injects the current
  ``traceparent`` into the response for downstream propagation.
- ``TraceSampler`` — sampling policy (``always`` / ``never`` / ``ratio``)
  applied to root requests; requests with a valid inbound ``traceparent``
  inherit the parent's ``sampled`` decision.  Dropped requests record no
  span but still propagate a ``sampled=0`` ``traceparent``.

Usage::

    from nova.observability.trace import TraceMiddleware, trace_span_start, trace_span_end
    from nova.observability.sampler import TraceSampler

    var tm = TraceMiddleware(service_name="payments", sampler=TraceSampler("ratio", 0.25))
    app.add_middleware(tm.install()^)

    # Inside a handler — the HTTP root span is already the current
    # context, so this child span links into the request trace:
    var sid = trace_span_start("db.query")
    ...
    trace_span_end(sid)
"""

from std.collections import Dict, Optional
from std.python import Python, PythonObject
from nova.http import Response

from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.middlewares._config import _mw_config_get, _mw_config_store, _next_id
from nova.observability.sampler import TraceSampler, sampler_decide

from nova.observability.trace.store import (
    _set_dict,
    _is_py_none,
    _new_hex_id,
)
from nova.observability.trace.context import (
    TraceContext,
    TraceState,
    TraceStateEntry,
    trace_parse_traceparent,
    trace_build_traceparent,
    trace_parse_tracestate,
    trace_build_tracestate,
    trace_state_upsert,
    trace_state_remove,
    _state_to_py_ts,
    _set_tracestate,
    _current_tracestate,
    _serialize_py_ts,
    _current_context,
)
from nova.observability.trace.span import (
    trace_span_start,
    trace_span_end,
    _span_start_with_parent,
)
from nova.observability.trace.export import (
    trace_export_ndjson,
    trace_reset,
)


# ══════════════════════════════════════════════════════════════════════════════
# TraceMiddleware — automatic per-request root spans
# ══════════════════════════════════════════════════════════════════════════════


struct TraceMiddleware(Movable, Copyable):
    """Creates a root span per HTTP request and propagates ``traceparent``.

    - Parses an inbound ``traceparent`` header (when present) and makes
      the HTTP span a child of the caller's span, so distributed traces
      continue across services.
    - Generates a fresh trace id when the header is absent or invalid.
    - Applies the ``sampler`` policy: root requests are recorded according
      to ``always`` / ``never`` / ``ratio``, while requests with a valid
      inbound ``traceparent`` inherit the parent's ``sampled`` flag (a
      sampled parent stays sampled for trace continuity; a dropped parent
      is not re-sampled).  Dropped requests record no span but still
      propagate a ``sampled=0`` ``traceparent`` so downstream services see
      the leg was not sampled.
    - Records the root span into the shared span store with
      ``http.method`` / ``http.url`` / ``service.name`` attributes.
    - Injects the current ``traceparent`` into the response header so
      downstream callers can keep the trace alive.

    Usage::

        var tm = TraceMiddleware(service_name="payments", sampler=TraceSampler("ratio", 0.25))
        app.add_middleware(tm.install()^)
    """

    var service_name: String
    var exclude_path: String
    var sampler: TraceSampler
    """Sampling policy — ``always`` (default) records every request."""

    def __init__(
        out self,
        service_name: String = "nova",
        exclude_path: String = "",
        sampler: TraceSampler = TraceSampler(),
    ):
        self.service_name = service_name
        self.exclude_path = exclude_path
        self.sampler = sampler

    def install(mut self) raises -> MiddlewareHandler:
        """Store the config and return a ``MiddlewareHandler``."""
        var config = Python.dict()
        _set_dict(config, "service_name", PythonObject(self.service_name))
        _set_dict(config, "exclude_path", PythonObject(self.exclude_path))
        _set_dict(config, "sampler_kind", PythonObject(self.sampler.kind))
        _set_dict(config, "sampler_ratio", PythonObject(self.sampler.ratio))
        var key = "trace_" + String(_next_id())
        _mw_config_store(key, config)
        return MiddlewareHandler(_trace_mw_fn, key)


def _trace_mw_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Middleware function: sampled root span around ``pipeline`` + propagation."""
    var config = _mw_config_get(pipeline.current_config_key())
    var service_name = String(Python.evaluate("lambda c: c.get('service_name', 'nova')")(config))
    var exclude = String(Python.evaluate("lambda c: c.get('exclude_path', '')")(config))
    var sampler_kind = String(Python.evaluate("lambda c: c.get('sampler_kind', 'always')")(config))
    var sampler_ratio = Float64(
        py=Python.float(Python.evaluate("lambda c: c.get('sampler_ratio', 1.0)")(config))
    )

    var req_path = String(req.url)
    if exclude != "" and req_path == exclude:
        return pipeline.next(req^)

    # Inbound propagation: join the caller's trace when a valid header exists.
    var trace_id = ""
    var parent_id = ""
    var parent_sampled = Optional[Bool]()
    var inbound = req.header("traceparent")
    if inbound != "":
        var parsed = trace_parse_traceparent(inbound)
        if parsed:
            trace_id = parsed.value().trace_id
            parent_id = parsed.value().span_id
            parent_sampled = Optional[Bool](parsed.value().sampled)

    # Inbound tracestate: adopt the caller's vendor state when valid,
    # otherwise clear it.  The thread-local store is reset on every
    # request so state never leaks between requests on a reused thread.
    var inbound_ts = req.header("tracestate")
    var ts_py = PythonObject(None)
    if inbound_ts != "":
        var parsed_ts = trace_parse_tracestate(inbound_ts)
        if parsed_ts:
            ts_py = _state_to_py_ts(parsed_ts.value().copy())
    _set_tracestate(ts_py)

    # Sampling decision: a valid inbound parent decides (a sampled parent
    # must stay sampled for trace continuity; a dropped parent is not
    # re-sampled); root requests use the configured policy.
    if trace_id == "":
        trace_id = _new_hex_id(16)
    var sampler = TraceSampler(sampler_kind, sampler_ratio)
    var sampled = sampler_decide(sampler, trace_id, parent_sampled)

    if not sampled:
        # Dropped: no span is recorded, but propagation continues with a
        # fresh span id and the sampled=0 flag so downstream services see
        # this leg of the trace was not sampled.  tracestate still echoes.
        var drop_span_id = _new_hex_id(8)
        var outbound_tp = trace_build_traceparent(trace_id, drop_span_id, sampled=False)
        try:
            var resp = pipeline.next(req^)
            resp.headers.set("traceparent", outbound_tp)
            var cur_ts = _current_tracestate()
            if not _is_py_none(cur_ts):
                var ts_len = Int(py=Python.int(Python.evaluate("lambda d: len(d)")(cur_ts)))
                if ts_len > 0:
                    resp.headers.set("tracestate", _serialize_py_ts(cur_ts))
            return resp^
        except e:
            raise Error(String(e))

    var attrs = Dict[String, String]()
    attrs["http.method"] = req.method
    attrs["http.url"] = String(req.url)
    attrs["service.name"] = service_name

    var span_id = _span_start_with_parent(
        "HTTP " + req.method + " " + String(req.url), trace_id, parent_id, attrs
    )
    # Read back the resolved trace id (freshly generated when absent).
    var ctx = _current_context()
    var trace_id_out = String(Python.evaluate("lambda c: c['traceId']")(ctx))
    var outbound_tp2 = trace_build_traceparent(trace_id_out, span_id)

    try:
        var resp = pipeline.next(req^)
        resp.headers.set("traceparent", outbound_tp2)
        # Outbound tracestate: echo the (possibly modified) vendor state.
        # Handlers may call trace_state_upsert/remove to annotate it.
        var cur_ts = _current_tracestate()
        if not _is_py_none(cur_ts):
            var ts_len = Int(py=Python.int(Python.evaluate("lambda d: len(d)")(cur_ts)))
            if ts_len > 0:
                resp.headers.set("tracestate", _serialize_py_ts(cur_ts))
        trace_span_end(span_id, "ok")
        return resp^
    except e:
        trace_span_end(span_id, "error")
        raise Error(String(e))
