"""OpenTelemetry OTLP/HTTP exporter for Nova spans.

Zero-SDK OTLP export — same philosophy as :mod:`nova.observability.trace`:
no dependency on ``opentelemetry-python``; the in-memory span store is
serialized to an OTLP/HTTP+JSON ``ExportTraceServiceRequest`` using only
the Python standard library (``base64``/``json``/``urllib``) and POSTed
to an OTLP collector, so Nova's W3C TraceContext data can be consumed by
any standard observability backend:

- OpenTelemetry Collector (HTTP receiver, default port 4318)
- Grafana Tempo (OTLP HTTP endpoint)
- Jaeger v2 (OTLP HTTP)
- SaaS vendors (Honeycomb / Splunk OTel Collector / New Relic, etc.)

Quick start::

    from nova.observability import OtlpExporter

    var exp = OtlpExporter(endpoint="http://localhost:4318/v1/traces")
    print(exp.export())          # synchronous export; 2xx clears the span store

    exp.export_async()           # background-thread export, non-blocking

Or use the env-var defaults (convenience function)::

    NOVA_OTLP_ENDPOINT=http://collector:4318/v1/traces
    NOVA_OTLP_SERVICE_NAME=payments
    from nova.observability import otlp_export_now
    print(otlp_export_now())

OTLP/HTTP encoding notes (OTLP v1.1, protobuf JSON mapping):

- ``POST /v1/traces``, ``Content-Type: application/json``
- ``traceId``/``spanId``/``parentSpanId`` are base64-encoded raw bytes
- ``startTimeUnixNano``/``endTimeUnixNano`` are uint64 nanoseconds as strings
- ``kind = 2`` (SERVER); ``status.code`` 1=OK / 2=ERROR
- unclosed spans are closed at export time (``endNs == 0``)
"""

from std.collections import Dict
from std.os import getenv
from std.python import Python, PythonObject

from nova.observability.trace.native import native_clear
from nova.observability.trace.store import _span_records_to_py


# ══════════════════════════════════════════════════════════════════════════════
# Python helper — payload building / HTTP POST / background export (module-level singleton)
# ══════════════════════════════════════════════════════════════════════════════


def _py_helper_code() -> String:
    """Return the embedded Python helper source (built lazily per call)."""
    return String(
        """
import base64
import json
import threading
import time
import urllib.error
import urllib.request


def _b64(hex_str):
    \"\"\"16/32-char hex id -> standard base64 of the raw bytes.\"\"\"
    try:
        return base64.b64encode(bytes.fromhex(hex_str)).decode("ascii")
    except Exception:
        return ""


def _final_end_ns(rec, now_ns):
    \"\"\"Closed span end time, or *now* for unclosed spans.\"\"\"
    end = rec[5] or 0
    return end if end else now_ns


def build_payload(store, service_name, sdk_version):
    \"\"\"Serialize the span store as an OTLP/HTTP+JSON ExportTraceServiceRequest.\"\"\"
    now_ns = time.time_ns()
    resource_attrs = [
        {"key": "service.name", "value": {"stringValue": service_name}},
        {"key": "telemetry.sdk.name", "value": {"stringValue": "nova"}},
        {"key": "telemetry.sdk.language", "value": {"stringValue": "mojo"}},
        {"key": "telemetry.sdk.version", "value": {"stringValue": sdk_version}},
    ]
    spans = []
    for rec in store:
        try:
            span = {
                "traceId": _b64(str(rec[0])),
                "spanId": _b64(str(rec[1])),
                "name": str(rec[3]),
                "kind": 2,
                "startTimeUnixNano": str(rec[4]),
                "endTimeUnixNano": str(_final_end_ns(rec, now_ns)),
            }
        except Exception:
            continue
        parent = rec[2] or ""
        if parent:
            span["parentSpanId"] = _b64(str(parent))
        flat = rec[8]
        attr_list = [
            {"key": str(flat[i]), "value": {"stringValue": str(flat[i + 1])}}
            for i in range(0, len(flat), 2)
        ]
        if attr_list:
            span["attributes"] = attr_list
        status = rec[6] or "ok"
        span["status"] = {"code": 1 if status != "error" else 2}
        spans.append(span)
    return json.dumps(
        {
            "resourceSpans": [
                {
                    "resource": {"attributes": resource_attrs},
                    "scopeSpans": [
                        {
                            "scope": {"name": "nova.trace", "version": sdk_version},
                            "spans": spans,
                        }
                    ],
                }
            ]
        },
        separators=(",", ":"),
    )


def post(url, body, headers, timeout):
    \"\"\"POST *body* to *url*; returns (status, response_text).\"\"\"
    req = urllib.request.Request(
        url, data=body.encode("utf-8"), headers=headers, method="POST"
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")
    except Exception as e:
        return 0, str(e)


def export_background(endpoint, service_name, headers, timeout, store, sdk_version):
    \"\"\"Fire-and-forget export in a daemon thread; clears store on 2xx.\"\"\"
    def _run():
        try:
            body = build_payload(store, service_name, sdk_version)
            hdrs = {"Content-Type": "application/json"}
            hdrs.update(headers or {})
            status, _ = post(endpoint, body, hdrs, timeout)
            if 200 <= status < 300:
                # This thread runs in Python and cannot call back into
                # Mojo, and the snapshot is a copy — clearing it would
                # clear nothing. Leave the id of the last span shipped;
                # the next read of the store drops everything up to it.
                __import__('sys')._nova_trace_pending_drain = store[-1][1]
        except Exception:
            pass

    threading.Thread(target=_run, daemon=True).start()
"""
    )


def _get_ns() raises -> PythonObject:
    """Return the helper module, creating and registering it on first use.

    Mojo has no module-level mutable globals; once the helper module is
    registered in ``sys.modules``, its module-level state survives across
    calls (same pattern as :mod:`nova.llm.max_engine`).
    """
    var ensure = Python.evaluate(
        "lambda code: __import__('sys').modules.get('_nova_otlp_helper')"
        " or (lambda m: ("
        "exec(code, m.__dict__),"
        "__import__('sys').modules.__setitem__('_nova_otlp_helper', m),"
        "m)[-1])(__import__('types').ModuleType('_nova_otlp_helper'))"
    )
    return ensure(PythonObject(_py_helper_code()))


def _env_or(key: String, default: String) raises -> String:
    """Read an environment variable with a fallback default (native)."""
    var v = getenv(key, default)
    if v.byte_length() == 0:
        return default
    return v


def _sdk_version() -> String:
    """Nova SDK version embedded in the ``telemetry.sdk.version`` resource attr.

    Single source of truth is the root ``VERSION`` file (see README
    "版本与兼容性承诺") — mirrors ``main._framework_version``.  Falls back
    to a constant when ``VERSION`` is absent (e.g. installed as a
    dependency outside the repo).
    """
    try:
        var raw: String
        with open("VERSION", "r") as f:
            raw = f.read()
        var v = String(raw.strip())
        if v.byte_length() > 0:
            return v
        return "1.0.0"
    except:
        return "1.0.0"


def _snapshot_spans() raises -> PythonObject:
    """Every recorded span, as Python sees it.

    The same data :func:`nova.observability.trace.trace_export_ndjson`
    serializes — OTLP export is an alternative consumer of the same
    store. The spans live in Mojo; this is where they cross over, once
    per export, in the nine-slot shape the helper below is written
    against.
    """
    return _span_records_to_py()


# ══════════════════════════════════════════════════════════════════════════════
# OtlpExporter
# ══════════════════════════════════════════════════════════════════════════════


struct OtlpExporter(Movable, Copyable):
    """Exports the in-memory span store to an OTLP/HTTP collector.

    Args:
        endpoint: Full OTLP traces URL (default ``http://localhost:4318/v1/traces``).
        service_name: Value of the ``service.name`` resource attribute.
        timeout_s: HTTP request timeout in seconds.
        headers: Extra request headers (e.g. ``x-otlp-api-key``) — sent
            alongside ``Content-Type: application/json``.
    """

    var endpoint: String
    var service_name: String
    var timeout_s: Float64
    var headers: Dict[String, String]

    def __init__(
        out self,
        endpoint: String = "http://localhost:4318/v1/traces",
        service_name: String = "nova",
        timeout_s: Float64 = 5.0,
        headers: Dict[String, String] = Dict[String, String](),
    ):
        self.endpoint = endpoint
        self.service_name = service_name
        self.timeout_s = timeout_s
        self.headers = headers.copy()

    def build_payload(mut self) raises -> String:
        """Serialize the current span store as an OTLP/HTTP+JSON request body.

        Pure serialization — no network I/O.  Unclosed spans are closed
        with the current time.
        """
        var store = _snapshot_spans()
        var payload = Python.evaluate(
            "lambda m, s, n, v: m.build_payload(s, n, v)"
        )(_get_ns(), store, PythonObject(self.service_name), PythonObject(_sdk_version()))
        return String(payload)

    def export(mut self) raises -> String:
        """POST all recorded spans to the collector endpoint.

        Returns a ``"<status>: <body>"`` summary.  The span store is
        cleared only after a successful (2xx) export — a failed export
        keeps the spans so a retry can resend them.  Returns
        ``"(no spans)"`` without sending when the store is empty.
        """
        var store = _snapshot_spans()
        var n = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(store)))
        if n == 0:
            return "(no spans)"
        var body = self.build_payload()
        var hdrs = Python.dict()
        _ = hdrs.__setitem__(
            PythonObject("Content-Type"), value=PythonObject("application/json")
        )
        for kv in self.headers.items():
            _ = hdrs.__setitem__(
                PythonObject(kv.key), value=PythonObject(kv.value)
            )
        var result = Python.evaluate("lambda m, u, b, h, t: m.post(u, b, h, t)")(
            _get_ns(),
            PythonObject(self.endpoint),
            PythonObject(body),
            hdrs,
            Python.float(self.timeout_s),
        )
        var status = Int(py=Python.int(Python.evaluate("lambda r: r[0]")(result)))
        var resp_body = String(Python.evaluate("lambda r: r[1]")(result))
        if status >= 200 and status < 300:
            # The snapshot is a copy — draining means clearing the Mojo
            # store it came from, not the copy.
            native_clear()
        return String(status) + ": " + resp_body

    def export_async(mut self) raises:
        """Export in a background daemon thread (fire-and-forget).

        The store, endpoint, headers and timeout are snapshotted into the
        worker thread, so the calling request handler never blocks on
        network I/O.  The store is cleared by the worker on a 2xx
        response.
        """
        var store = _snapshot_spans()
        var hdrs = Python.dict()
        for kv in self.headers.items():
            _ = hdrs.__setitem__(
                PythonObject(kv.key), value=PythonObject(kv.value)
            )
        _ = Python.evaluate(
            "lambda m, e, s, h, t, st, v: m.export_background(e, s, h, t, st, v)"
        )(
            _get_ns(),
            PythonObject(self.endpoint),
            PythonObject(self.service_name),
            hdrs,
            Python.float(self.timeout_s),
            store,
            PythonObject(_sdk_version()),
        )


# ══════════════════════════════════════════════════════════════════════════════
# Convenience — environment-configured one-shot export
# ══════════════════════════════════════════════════════════════════════════════


def otlp_export_now() raises -> String:
    """One-shot export with environment-configured defaults.

    Reads ``NOVA_OTLP_ENDPOINT`` (default ``http://localhost:4318/v1/traces``),
    ``NOVA_OTLP_SERVICE_NAME`` (default ``nova``) and
    ``NOVA_OTLP_TIMEOUT_S`` (default ``5``).  Equivalent to constructing an
    :class:`OtlpExporter` from the environment and calling :meth:`export`.
    """
    var endpoint = _env_or("NOVA_OTLP_ENDPOINT", "http://localhost:4318/v1/traces")
    var svc = _env_or("NOVA_OTLP_SERVICE_NAME", "nova")
    var timeout = Float64(_env_or("NOVA_OTLP_TIMEOUT_S", "5"))
    var exp = OtlpExporter(endpoint=endpoint, service_name=svc, timeout_s=timeout)
    return exp.export()
