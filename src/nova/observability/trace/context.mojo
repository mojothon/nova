"""W3C TraceContext — traceparent, tracestate and thread-local context.

Second layer of the ``nova.observability.trace`` package: pure W3C wire
parsing/serialization (``traceparent`` + ``tracestate``) plus the
per-thread current-span context and request tracestate.  Depends only on
:mod:`nova.observability.trace.store`; consumed by ``span`` / ``export``
and the ``TraceMiddleware`` facade.
"""

from std.collections import List, Optional

from nova.observability.trace.native import (
    SpanContext,
    native_clear_current,
    native_current,
    native_set_current,
    native_ts_active,
    native_ts_clear,
    native_ts_index_of,
    native_ts_pairs,
    native_ts_remove,
    native_ts_set,
    native_ts_upsert,
)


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


def _hex_val(b: Int) -> Int:
    """Value of one hex digit byte — only ever called on validated hex."""
    if b >= 48 and b <= 57:  # '0'..'9'
        return b - 48
    if b >= 97 and b <= 102:  # 'a'..'f'
        return b - 87
    return b - 55  # 'A'..'F'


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

    # Two hex digits, already validated: decoding them here instead of
    # handing them to Python's int() keeps the inbound-header path — which
    # runs once per request — off CPython.
    var p = flags.unsafe_ptr()
    var flag_val = _hex_val(Int(p[unsafe_offset=0])) * 16 + _hex_val(
        Int(p[unsafe_offset=1])
    )
    var sampled = (flag_val & 1) == 1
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


def _set_tracestate(state: Optional[TraceState]) raises:
    """Adopt *state* as this thread's tracestate (``None`` clears it).

    Flat ``[k, v, ...]`` on the way in: the store keeps pairs rather than
    a map, same as span attributes, and for the same reason — it is
    rebuilt into a ``TraceState`` only when something asks for one.
    """
    if not state:
        native_ts_clear()
        return
    var pairs = List[String]()
    for i in range(len(state.value().entries)):
        pairs.append(state.value().entries[i].key)
        pairs.append(state.value().entries[i].value)
    native_ts_set(pairs)


def _clear_tracestate() raises:
    """Drop this thread's tracestate — unset, not merely emptied."""
    native_ts_clear()


def _current_tracestate() raises -> Optional[TraceState]:
    """This thread's tracestate, or ``None`` when none is set.

    ``None`` means "no tracestate at all", which is not the same as an
    empty one: W3C has an empty-but-present state propagate as ``""``.
    """
    if not native_ts_active():
        return None
    var pairs = native_ts_pairs()
    var out = TraceState()
    var i = 0
    while i < len(pairs):
        out.entries.append(TraceStateEntry(pairs[i], pairs[i + 1]))
        i += 2
    return Optional[TraceState](out^)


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
    if native_ts_index_of(key) >= 0:
        native_ts_upsert(key, value)
        return True
    var n = len(native_ts_pairs()) // 2
    if n >= 32:
        return False
    # The 512-char cap is on the serialized header, so measure what the
    # header would be — in Mojo, since this runs inside a request.
    var ser = String("")
    var cur = _current_tracestate()
    if cur:
        ser = trace_build_tracestate(cur.value().copy())
    var new_len = (
        ser.byte_length() + (1 if n > 0 else 0) + key.byte_length() + 1 + value.byte_length()
    )
    if new_len > 512:
        return False
    native_ts_upsert(key, value)
    return True


def trace_state_remove(key: String) raises -> Bool:
    """Remove *key* from the current request's tracestate.

    Returns ``False`` when there is no active tracestate or the key is
    absent.  Note: when a middleware is installed, an inbound tracestate
    is always active (possibly empty), so removing a missing key returns
    ``False`` while an empty-but-active state still propagates as ``""``.
    """
    if not native_ts_active():
        return False
    return native_ts_remove(key)


# ── Current-span context (thread-local) ──────────────────────────────────────


def _current_context() raises -> SpanContext:
    """This thread's current span; ``.active`` is False when there is none.

    A Mojo struct rather than a Python tuple: this is read and written on
    every span start and end, and each of those was a Python crossing
    before (GIL plus a tuple to build). The ``idx`` it carries is what
    lets :func:`trace_span_end` close the current span in constant time.
    """
    return native_current()


def _set_context(trace_id: String, span_id: String, idx: Int = -1) raises:
    """Make *span_id* the thread's current span.

    *idx* is that span's own position in the span store, or ``-1`` when
    it is not known. It rides along in the context so
    :func:`trace_span_end` can close the current span in constant time
    instead of walking the whole store — the store is never trimmed
    between exports, so that walk cost grew with every span the process
    had *ever* recorded, which made each request slower than the last.
    """
    native_set_current(trace_id, span_id, idx)


def _current_context_idx() raises -> Int:
    """The current span's store index, or ``-1`` when absent or unknown."""
    return native_current().idx


def _clear_context() raises:
    native_clear_current()
