"""OpenTelemetry-style distributed tracing for Nova.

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

from std.collections import List, Dict, Optional
from std.python import Python, PythonObject
from nova.http import Response

from nova.core.clock import wall_clock_ns
from nova.core.rand import random_hex
from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.observability.sampler import TraceSampler, sampler_decide


# ══════════════════════════════════════════════════════════════════════════════
# Shared stores (Python-backed, same pattern as metrics.mojo)
# ══════════════════════════════════════════════════════════════════════════════


def _trace_store() raises -> PythonObject:
    """The list of recorded span dicts in ``sys._nova_trace_spans``."""
    var sys = Python.import_module("sys")
    var has_it = Python.evaluate("lambda s: int(hasattr(s, '_nova_trace_spans'))")(sys)
    if Int(py=Python.int(has_it)) == 0:
        Python.evaluate("lambda s: setattr(s, '_nova_trace_spans', [])")(sys)
    return Python.evaluate("lambda s: s._nova_trace_spans")(sys)


def _trace_tls() raises -> PythonObject:
    """Per-thread current-span context (``threading.local``).

    Holding the current ``{traceId, spanId}`` in thread-local storage
    keeps nested spans correct even when Flare dispatches requests from
    different threads (and across worker processes the store is shared
    but each thread keeps its own in-flight context).
    """
    var sys = Python.import_module("sys")
    var has_it = Python.evaluate("lambda s: int(hasattr(s, '_nova_trace_tls'))")(sys)
    if Int(py=Python.int(has_it)) == 0:
        var threading = Python.import_module("threading")
        Python.evaluate("lambda s, t: setattr(s, '_nova_trace_tls', t.local())")(
            sys, threading
        )
    return Python.evaluate("lambda s: s._nova_trace_tls")(sys)


def _set_dict(entry: PythonObject, key: String, value: PythonObject) raises:
    """``entry[key] = value`` (Mojo 1.0b2 needs the explicit lambda)."""
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        entry, PythonObject(key), value
    )


def _is_py_none(obj: PythonObject) raises -> Bool:
    """True when *obj* is Python ``None``."""
    var _is_none = Python.evaluate("lambda o: int(o is None)")
    return Int(py=Python.int(_is_none(obj))) != 0


def _now_ns() -> Int:
    """Wall-clock nanoseconds since the Unix epoch — native.

    Reads ``CLOCK_REALTIME`` directly (no Python ``time`` round-trip);
    see :func:`nova.core.clock.wall_clock_ns`.
    """
    return wall_clock_ns()


def _new_hex_id(byte_len: Int) raises -> String:
    """Random hex string of ``2 * byte_len`` chars.

    16 bytes → 32-char trace id; 8 bytes → 16-char span id (W3C sizes).
    Drawn natively from the OS CSPRNG (``/dev/urandom``).
    """
    return random_hex(byte_len)


# ══════════════════════════════════════════════════════════════════════════════
# W3C traceparent
# ══════════════════════════════════════════════════════════════════════════════


struct TraceContext(Movable, Copyable):
    """A parsed W3C ``traceparent`` header value."""

    var trace_id: String
    """32-hex-character trace id."""
    var span_id: String
    """16-hex-character parent span id."""
    var sampled: Bool
    """True when the ``sampled`` flag (bit 0) is set."""

    def __init__(out self, trace_id: String, span_id: String, sampled: Bool):
        self.trace_id = trace_id
        self.span_id = span_id
        self.sampled = sampled


def _is_hex_str(s: String, n: Int) -> Bool:
    """True when *s* is exactly *n* hex characters (case-insensitive).

    Byte-wise check over the UTF-8 payload — any byte outside the hex
    alphabet (including any multibyte sequence) fails immediately.
    """
    if s.byte_length() != n:
        return False
    var p = s.unsafe_ptr()
    for i in range(n):
        var b = Int(p[unsafe_offset=i])
        var is_digit = b >= 48 and b <= 57      # '0'..'9'
        var is_lower = b >= 97 and b <= 102     # 'a'..'f'
        var is_upper = b >= 65 and b <= 70      # 'A'..'F'
        if not (is_digit or is_lower or is_upper):
            return False
    return True


def _all_zero_hex(s: String) -> Bool:
    """True when *s* is all ``0`` characters (invalid per W3C)."""
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        if Int(p[unsafe_offset=i]) != 48:
            return False
    return True


def trace_parse_traceparent(header: String) raises -> Optional[TraceContext]:
    """Parse a W3C ``traceparent`` header value.

    Expected format: ``version-trace-id-parent-id-flags`` with version
    ``00``, a 32-hex trace id, a 16-hex span id and a 2-hex flags byte.
    Returns ``None`` when the value is empty, truncated, contains
    non-hex characters, uses an all-zero id, or has an unknown version —
    callers then start a fresh trace.

    Sampling is derived from bit 0 of the flags byte (``sampled``).
    """
    if header.byte_length() == 0:
        return None
    var parts = header.split("-")
    if len(parts) != 4:
        return None
    var version = String(parts[0])
    var trace_id = String(parts[1])
    var span_id = String(parts[2])
    var flags = String(parts[3])

    if version != "00":
        return None
    if not _is_hex_str(trace_id, 32) or _all_zero_hex(trace_id):
        return None
    if not _is_hex_str(span_id, 16) or _all_zero_hex(span_id):
        return None
    if not _is_hex_str(flags, 2):
        return None

    var sampled = False
    var flag_int = Python.evaluate("lambda f: int(f, 16)")(PythonObject(flags))
    if Int(py=Python.int(flag_int)) & 1 == 1:
        sampled = True
    return Optional[TraceContext](TraceContext(trace_id, span_id, sampled))


def trace_build_traceparent(trace_id: String, span_id: String, sampled: Bool = True) raises -> String:
    """Build a ``traceparent`` header value for *trace_id* / *span_id*."""
    var flags = "01" if sampled else "00"
    return "00-" + trace_id + "-" + span_id + "-" + flags


# ══════════════════════════════════════════════════════════════════════════════
# W3C tracestate
# ══════════════════════════════════════════════════════════════════════════════


struct TraceStateEntry(Movable, Copyable):
    """A single ``key=value`` member of a W3C ``tracestate`` header."""

    var key: String
    """Validated ``tracestate`` key (``simple-key`` or ``tenant@system``)."""
    var value: String
    """Opaque value — printable ASCII without ``,`` or ``=``."""

    def __init__(out self, key: String, value: String):
        self.key = key
        self.value = value


struct TraceState(Movable, Copyable):
    """A parsed W3C ``tracestate`` header value.

    Order-preserving list of ``TraceStateEntry`` — up to 32 members,
    512 characters total, each key/value at most 256 characters.
    """

    var entries: List[TraceStateEntry]

    def __init__(out self):
        self.entries = List[TraceStateEntry]()

    def __init__(out self, entries: List[TraceStateEntry]):
        self.entries = entries.copy()


def _ts_ok_char(b: Int) -> Bool:
    """True when byte *b* is in ``[a-z0-9-_.*]`` (ASCII)."""
    if b >= 97 and b <= 122:
        return True
    if b >= 48 and b <= 57:
        return True
    if b == 45 or b == 95 or b == 46 or b == 42:  # - _ . *
        return True
    return False


def _ts_simple_key_ok(k: String) -> Bool:
    """True when *k* matches ``[a-z0-9][a-z0-9-_.*]{0,255}`` (W3C simple-key)."""
    if k.byte_length() == 0 or k.byte_length() > 256:
        return False
    var p = k.unsafe_ptr()
    var b0 = Int(p[unsafe_offset=0])
    if not ((b0 >= 97 and b0 <= 122) or (b0 >= 48 and b0 <= 57)):
        return False
    for i in range(1, k.byte_length()):
        if not _ts_ok_char(Int(p[unsafe_offset=i])):
            return False
    return True


def _ts_tenant_ok(t: String) -> Bool:
    """True when *t* matches ``[a-z0-9][a-z0-9-_.*]{0,126}`` (W3C tenant id)."""
    if t.byte_length() == 0 or t.byte_length() > 127:
        return False
    var p = t.unsafe_ptr()
    var b0 = Int(p[unsafe_offset=0])
    if not ((b0 >= 97 and b0 <= 122) or (b0 >= 48 and b0 <= 57)):
        return False
    for i in range(1, t.byte_length()):
        if not _ts_ok_char(Int(p[unsafe_offset=i])):
            return False
    return True


def _ts_system_ok(s: String) -> Bool:
    """True when *s* matches ``[a-z][a-z0-9-_.*]{0,13}`` (W3C system id)."""
    if s.byte_length() == 0 or s.byte_length() > 14:
        return False
    var p = s.unsafe_ptr()
    var b0 = Int(p[unsafe_offset=0])
    if not (b0 >= 97 and b0 <= 122):
        return False
    for i in range(1, s.byte_length()):
        if not _ts_ok_char(Int(p[unsafe_offset=i])):
            return False
    return True


def _ts_value_ok(v: String) -> Bool:
    """True when *v* is printable ASCII 1-256 chars (0x20-0x7e).

    The W3C ``,``/``=`` exclusions are enforced separately in
    :func:`_ts_member_ok` since both fall inside the printable range.
    """
    if v.byte_length() == 0 or v.byte_length() > 256:
        return False
    var p = v.unsafe_ptr()
    for i in range(v.byte_length()):
        var b = Int(p[unsafe_offset=i])
        if b < 0x20 or b > 0x7E:
            return False
    return True


def _ts_member_ok(member: String) -> Bool:
    """True when *member* is a valid ``key=value`` tracestate pair.

    The key is either a W3C ``simple-key`` or a ``tenant@system``
    two-part key; the value is printable ASCII (1-256 chars) excluding
    ``,`` and ``=``.  Mirrors the OpenTelemetry Python validators with
    pure-Mojo byte checks (no ``re`` dependency).
    """
    var eq = member.find("=")
    if eq == -1:
        return False
    var key = String(member[byte=0:eq])
    var value = String(member[byte=eq + 1:])
    if key.byte_length() == 0 or value.byte_length() == 0:
        return False
    if key.byte_length() > 256 or value.byte_length() > 256:
        return False
    if value.find(",") != -1 or value.find("=") != -1:
        return False
    if not _ts_value_ok(value):
        return False
    var at = key.find("@")
    if at == -1:
        return _ts_simple_key_ok(key)
    var tenant = String(key[byte=0:at])
    var system = String(key[byte=at + 1:])
    return _ts_tenant_ok(tenant) and _ts_system_ok(system)


def _py_ts_to_state(ts: PythonObject) raises -> TraceState:
    """Convert an order-preserving Python dict to a ``TraceState``."""
    var out = TraceState()
    var n = Int(py=Python.int(Python.evaluate("lambda d: len(d)")(ts)))
    for i in range(n):
        var key = String(Python.evaluate("lambda d, i: list(d.keys())[i]")(ts, Python.int(i)))
        var value = String(Python.evaluate("lambda d, i: list(d.values())[i]")(ts, Python.int(i)))
        out.entries.append(TraceStateEntry(key, value))
    return out^


def _state_to_py_ts(state: TraceState) raises -> PythonObject:
    """Convert a ``TraceState`` to an order-preserving Python dict.

    Duplicate keys keep their first value (``setdefault``), matching the
    W3C guidance that a member repeated later in the header is ignored.
    """
    var d = Python.dict()
    for i in range(len(state.entries)):
        var e = state.entries[i].copy()
        _ = Python.evaluate("lambda d, k, v: d.setdefault(k, v)")(
            d, PythonObject(e.key), PythonObject(e.value)
        )
    return d


def _serialize_py_ts(ts: PythonObject) raises -> String:
    """Serialize an order-preserving dict to ``k1=v1,k2=v2``."""
    var s = Python.evaluate("lambda d: ','.join(k + '=' + v for k, v in d.items())")
    return String(s(ts))


def trace_parse_tracestate(header: String) raises -> Optional[TraceState]:
    """Parse and validate a W3C ``tracestate`` header value.

    Rules enforced (per W3C TraceContext):
    - empty header → ``None``; callers treat that as "no vendor state".
    - at most 32 members; total header at most 512 characters.
    - no leading / trailing / doubled commas (no empty members).
    - each ``key=value``: non-empty key/value; key is a valid
      ``simple-key`` or ``tenant@system`` (≤ 256 chars); value is
      printable ASCII 1-256 chars excluding ``,`` and ``=``.
    - duplicate keys keep their first occurrence (``setdefault``).

    Returns ``None`` for any violation — the header is then dropped and
    no vendor state propagates, matching the W3C discard-on-invalid rule.
    """
    if header.byte_length() == 0:
        return None
    # Outer shape: total length cap, no leading/trailing/doubled commas
    # (a doubled comma yields an empty member below, which is rejected),
    # then split into members (native ``String.split``).
    if header.byte_length() > 512:
        return None
    if header.startswith(",") or header.endswith(","):
        return None
    var parts = header.split(",")
    if len(parts) == 0 or len(parts) > 32:
        return None

    var state = TraceState()
    for i in range(len(parts)):
        var member = String(parts[i])
        if member.byte_length() == 0:
            return None  # doubled comma -> empty member
        if not _ts_member_ok(member):
            return None
        var eq = member.find("=")
        var key = String(member[byte=0:eq])
        var value = String(member[byte=eq + 1:])
        # Duplicate keys keep their first occurrence (W3C "ignore later").
        var dup = False
        for j in range(len(state.entries)):
            if state.entries[j].key == key:
                dup = True
                break
        if not dup:
            state.entries.append(TraceStateEntry(key, value))
    return Optional[TraceState](state^)


def trace_build_tracestate(state: TraceState) raises -> String:
    """Serialize a ``TraceState`` back to ``k1=v1,k2=v2``."""
    var out = String("")
    for i in range(len(state.entries)):
        if i > 0:
            out += ","
        out += state.entries[i].key + "=" + state.entries[i].value
    return out^


# ── Request-level tracestate (thread-local, mirrors the span context) ────────


def _ensure_tracestate() raises -> PythonObject:
    """The thread's current tracestate dict, creating it when absent."""
    var tls = _trace_tls()
    var cur = Python.evaluate("lambda t: getattr(t, 'tracestate', None)")(tls)
    if _is_py_none(cur):
        var d = Python.dict()
        Python.evaluate("lambda t, d: setattr(t, 'tracestate', d)")(tls, d)
        return d
    return cur


def _set_tracestate(val: PythonObject) raises:
    """Set the thread's tracestate (``None`` clears it)."""
    var tls = _trace_tls()
    Python.evaluate("lambda t, v: setattr(t, 'tracestate', v)")(tls, val)


def _current_tracestate() raises -> PythonObject:
    """The thread's tracestate dict, or Python ``None`` when unset."""
    var tls = _trace_tls()
    return Python.evaluate("lambda t: getattr(t, 'tracestate', None)")(tls)


def trace_state_upsert(key: String, value: String) raises -> Bool:
    """Add or replace *key* in the current request's tracestate.

    Replaces the value when *key* already exists (keeping its position);
    otherwise appends it, subject to the W3C limits (≤ 32 members, total
    ≤ 512 chars).  Returns ``False`` (no change) when the limits would be
    exceeded.  Callable from a handler inside ``TraceMiddleware`` — the
    result is injected into the response ``tracestate`` header, so a
    service can annotate the propagating vendor state.

    Outside a request (no middleware) this still works on the thread's
    context, but nothing serializes it until a middleware is installed.
    """
    var d = _ensure_tracestate()
    var has_key = Python.evaluate("lambda d, k: int(k in d)")(d, PythonObject(key))
    if Int(py=Python.int(has_key)) == 1:
        _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
            d, PythonObject(key), PythonObject(value)
        )
        return True
    var n = Int(py=Python.int(Python.evaluate("lambda d: len(d)")(d)))
    if n >= 32:
        return False
    var ser = _serialize_py_ts(d)
    var new_len = ser.byte_length() + (1 if n > 0 else 0) + key.byte_length() + 1 + value.byte_length()
    if new_len > 512:
        return False
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        d, PythonObject(key), PythonObject(value)
    )
    return True


def trace_state_remove(key: String) raises -> Bool:
    """Remove *key* from the current request's tracestate.

    Returns ``False`` when there is no active tracestate or the key is
    absent.  Note: when a middleware is installed, an inbound tracestate
    is always active (possibly empty), so removing a missing key returns
    ``False`` while an empty-but-active state still propagates as ``""``.
    """
    var d = _current_tracestate()
    if _is_py_none(d):
        return False
    var has_key = Python.evaluate("lambda d, k: int(k in d)")(d, PythonObject(key))
    if Int(py=Python.int(has_key)) == 0:
        return False
    Python.evaluate("lambda d, k: d.pop(k, None)")(d, PythonObject(key))
    return True


# ══════════════════════════════════════════════════════════════════════════════
# Span lifecycle
# ══════════════════════════════════════════════════════════════════════════════


def _record_to_dict(
    name: String,
    trace_id: String,
    span_id: String,
    parent_id: String,
    attrs: Dict[String, String],
) raises -> PythonObject:
    """A span record dict: ids, name, timestamps, status, attributes."""
    var rec = Python.dict()
    _set_dict(rec, "traceId", PythonObject(trace_id))
    _set_dict(rec, "spanId", PythonObject(span_id))
    _set_dict(rec, "parentSpanId", PythonObject(parent_id))
    _set_dict(rec, "name", PythonObject(name))
    _set_dict(rec, "startTimeUnixNano", PythonObject(_now_ns()))
    _set_dict(rec, "endNs", Python.int(0))
    _set_dict(rec, "status", PythonObject("ok"))
    var attrs_py = Python.dict()
    for kv in attrs.items():
        _set_dict(attrs_py, kv.key, PythonObject(kv.value))
    _set_dict(rec, "attrs", attrs_py)
    return rec


def _span_start_with_parent(
    name: String,
    trace_id: String,
    parent_id: String,
    attrs: Dict[String, String],
) raises -> String:
    """Start a span under an explicit parent and push it as current.

    When *trace_id* is empty a new trace is created.  Returns the new
    16-hex ``span_id`` and makes the span the thread's current context.
    """
    var tid = trace_id
    if tid == "":
        tid = _new_hex_id(16)
    var span_id = _new_hex_id(8)
    var rec = _record_to_dict(name, tid, span_id, parent_id, attrs)
    var store = _trace_store()
    _ = Python.evaluate("lambda l, r: l.append(r)")(store, rec)
    _set_context(tid, span_id)
    return span_id


def _current_context() raises -> PythonObject:
    """The thread's current ``{traceId, spanId}`` dict, or Python None."""
    var tls = _trace_tls()
    # getattr: a thread that never ran TraceMiddleware has no ``current``
    # attribute yet (standalone trace_span_start use) — treat as no context.
    return Python.evaluate("lambda t: getattr(t, 'current', None)")(tls)


def _set_context(trace_id: String, span_id: String) raises:
    var tls = _trace_tls()
    var ctx = Python.dict()
    _set_dict(ctx, "traceId", PythonObject(trace_id))
    _set_dict(ctx, "spanId", PythonObject(span_id))
    Python.evaluate("lambda t, c: setattr(t, 'current', c)")(tls, ctx)


def _clear_context() raises:
    var tls = _trace_tls()
    Python.evaluate("lambda t: setattr(t, 'current', None)")(tls)


def trace_span_start(
    name: String, attrs: Dict[String, String] = Dict[String, String]()
) raises -> String:
    """Start a child span under the thread's current context.

    When no span is active on this thread (standalone use outside a
    ``TraceMiddleware`` request), a new trace is started and this span
    becomes its root.  Returns the new 16-hex ``span_id``, which becomes
    the current context until :func:`trace_span_end` is called.

    Example::

        var sid = trace_span_start("db.query", {"table": "users"})
        try:
            ... run query ...
            trace_span_end(sid)
        except e:
            trace_span_end(sid, "error")
            raise e
    """
    var trace_id = ""
    var parent_id = ""
    var ctx = _current_context()
    if not _is_py_none(ctx):
        trace_id = String(Python.evaluate("lambda c: c['traceId']")(ctx))
        parent_id = String(Python.evaluate("lambda c: c['spanId']")(ctx))
    return _span_start_with_parent(name, trace_id, parent_id, attrs)


def trace_span_end(span_id: String, status: String = "ok") raises:
    """Close the span *span_id* and restore its parent as current context.

    *status* is ``"ok"`` or ``"error"``.  When the span is not the
    thread's current span (already closed or closed out of order) the
    context is left untouched.
    """
    var store = _trace_store()
    var n = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(store)))
    var found = False
    var parent_id = ""
    var rec_idx = Python.int(0)
    for i in range(n):
        var rec = Python.evaluate("lambda l, i: l[i]")(store, Python.int(i))
        var sid = String(Python.evaluate("lambda r: r['spanId']")(rec))
        if sid == span_id:
            found = True
            rec_idx = Python.int(i)
            parent_id = String(Python.evaluate("lambda r: r['parentSpanId']")(rec))
            break
    if not found:
        return

    var rec = Python.evaluate("lambda l, i: l[i]")(store, rec_idx)
    _ = Python.evaluate("lambda r: r.__setitem__('endNs', __import__('time').time_ns())")(rec)
    _ = Python.evaluate("lambda r, s: r.__setitem__('status', s)")(rec, PythonObject(status))

    # Restore the parent as current context (only when we are the current span).
    var ctx = _current_context()
    if _is_py_none(ctx):
        return
    var cur_span = String(Python.evaluate("lambda c: c['spanId']")(ctx))
    if cur_span != span_id:
        return
    if parent_id == "":
        _clear_context()
    else:
        var trace_id = String(Python.evaluate("lambda c: c['traceId']")(ctx))
        _set_context(trace_id, parent_id)


# ══════════════════════════════════════════════════════════════════════════════
# Export / reset
# ══════════════════════════════════════════════════════════════════════════════


def trace_export_ndjson() raises -> String:
    """Serialize all recorded spans as NDJSON — one JSON object per line.

    Each line carries ``traceId``, ``spanId``, ``parentSpanId``, ``name``,
    ``startTimeUnixNano``, ``status``, ``attrs`` and ``durationMs``
    (``null`` for unclosed spans).  Suitable for the structured NDJSON
    logger or direct ingestion by a collector.
    """
    var store = _trace_store()
    var n = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(store)))
    var json_mod = Python.import_module("json")
    var fmt = Python.evaluate(
        "lambda r, j: j.dumps(dict("
        "{k: v for k, v in r.items() if k != 'endNs'},"
        " durationMs=(None if r['endNs'] == 0 else round((r['endNs'] - r['startTimeUnixNano']) / 1e6, 3))),"
        " separators=(',', ':'))"
    )
    var out = String("")
    for i in range(n):
        var rec = Python.evaluate("lambda l, i: l[i]")(store, Python.int(i))
        out += String(fmt(rec, json_mod)) + "\n"
    return out^


def trace_reset() raises:
    """Clear all recorded spans, the current thread context and the
    current tracestate (for tests)."""
    var sys = Python.import_module("sys")
    var has_it = Python.evaluate("lambda s: int(hasattr(s, '_nova_trace_spans'))")(sys)
    if Int(py=Python.int(has_it)) == 1:
        Python.evaluate("lambda s: setattr(s, '_nova_trace_spans', [])")(sys)
    _clear_context()
    _set_tracestate(PythonObject(None))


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
        var sys_mod = Python.import_module("sys")
        sys_mod._nova_mw_trace_config = config
        return MiddlewareHandler(_trace_mw_fn)


def _trace_mw_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Middleware function: sampled root span around ``pipeline`` + propagation."""
    var config = Python.evaluate("lambda: getattr(__import__('sys'), '_nova_mw_trace_config', {})")()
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
