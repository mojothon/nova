"""Tests for trace sampling policy configuration (nova.observability.sampler).

Covers:
- TraceSampler validation (bad kind / out-of-range ratio / permissive
  non-ratio kinds)
- always / never / ratio root decisions
- TraceIdRatioBased-style boundaries: ratio 1.0 samples everything,
  ratio 0.0 samples nothing, known trace ids decide deterministically
- Parent inheritance: a sampled inbound parent forces sampling even under
  "never", a dropped parent is not re-sampled even under "always"
- sampler_from_env (NOVA_TRACE_SAMPLER / NOVA_TRACE_SAMPLER_ARG)
- TraceMiddleware integration via TestClient: dropped requests record no
  span but still propagate a sampled=0 traceparent; sampled parents are
  recorded with sampled=1; default (always) behaviour is unchanged
"""

from std.collections import List, Optional
from std.python import Python, PythonObject

from nova.http import Response, HeaderMap

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http.responses import text
from nova.testing.client import TestClient, body_text
from nova.observability import TraceMiddleware, TraceSampler
from nova.observability.trace import (
    trace_parse_traceparent,
    trace_export_ndjson,
    trace_reset,
)
from nova.observability.sampler import (
    sampler_decide,
    sampler_ratio_sample,
    sampler_from_env,
    SAMPLER_ALWAYS,
    SAMPLER_NEVER,
    SAMPLER_RATIO,
)


# ═══════════════════════════════════════════════════════════════════
#  Assertion helpers
# ═══════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def assert_equal(a: String, b: String, msg: String = "") raises:
    if a != b:
        var detail = msg if msg != "" else "assert_equal failed"
        raise Error(detail + ": '" + a + "' != '" + b + "'")


def assert_status(resp: Response, expected: Int, msg: String = "") raises:
    if resp.status != expected:
        var detail = msg if msg != "" else "status mismatch"
        raise Error(
            detail
            + ": expected "
            + String(expected)
            + ", got "
            + String(resp.status)
        )


def _contains(haystack: String, needle: String) -> Bool:
    return haystack.find(needle) >= 0


# ═══════════════════════════════════════════════════════════════════
#  Constructor validation
# ═══════════════════════════════════════════════════════════════════


def test_validate() raises:
    var raised = ""
    try:
        _ = TraceSampler("bogus")
    except err_k:
        raised = String(err_k)
    assert_true(
        raised.find("invalid sampler kind") != -1,
        "the kind error names the invariant: " + raised,
    )

    raised = ""
    try:
        _ = TraceSampler(SAMPLER_RATIO, -0.1)
    except err_l:
        raised = String(err_l)
    assert_true(
        raised.find("sampler ratio must be in [0.0, 1.0]") != -1,
        "the ratio error names its range: " + raised,
    )

    raised = ""
    try:
        _ = TraceSampler(SAMPLER_RATIO, 1.5)
    except err_h:
        raised = String(err_h)
    assert_true(
        raised.find("sampler ratio must be in [0.0, 1.0]") != -1,
        "the >1 ratio error names its range: " + raised,
    )

    # Non-ratio kinds accept any in-range ratio without using it.
    var s = TraceSampler(SAMPLER_ALWAYS, 0.5)
    assert_equal(s.kind, SAMPLER_ALWAYS, "always kind preserved")

    # Default construction is the unchanged always policy.
    var d = TraceSampler()
    assert_equal(d.kind, SAMPLER_ALWAYS, "default kind is always")
    assert_true(d.ratio == 1.0, "default ratio is 1.0")


# ═══════════════════════════════════════════════════════════════════
#  Root decisions (no inbound parent)
# ═══════════════════════════════════════════════════════════════════


def test_always_never() raises:
    var tid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    assert_true(
        sampler_decide(TraceSampler(SAMPLER_ALWAYS), tid, Optional[Bool]()),
        "always should sample every root request",
    )
    assert_true(
        not sampler_decide(TraceSampler(SAMPLER_NEVER), tid, Optional[Bool]()),
        "never should drop every root request",
    )


# ═══════════════════════════════════════════════════════════════════
#  Ratio boundaries and determinism
# ═══════════════════════════════════════════════════════════════════


def test_ratio_boundaries() raises:
    # Upper 8 bytes of these trace ids:
    #   tid1 = 0x0000000000000001  -> shifted 63-bit value 0
    #   tid2 = 0x8000000000000000  -> shifted value 2^62
    #   tid3 = 0x4000000000000000  -> shifted value 2^61
    var tid1 = "00000000000000010000000000000000"
    var tid2 = "80000000000000000000000000000000"
    var tid3 = "40000000000000000000000000000000"

    # ratio 1.0 samples everything; ratio 0.0 samples nothing.
    assert_true(sampler_ratio_sample(1.0, tid1), "ratio 1.0 samples tid1")
    assert_true(sampler_ratio_sample(1.0, tid2), "ratio 1.0 samples tid2")
    assert_true(sampler_ratio_sample(1.0, tid3), "ratio 1.0 samples tid3")
    assert_true(not sampler_ratio_sample(0.0, tid1), "ratio 0.0 drops tid1")
    assert_true(not sampler_ratio_sample(0.0, tid2), "ratio 0.0 drops tid2")
    assert_true(not sampler_ratio_sample(0.0, tid3), "ratio 0.0 drops tid3")

    # Known threshold comparisons (63-bit space, round(ratio * (2^63 - 1))):
    #   ratio 0.5  -> threshold 4611686018427387903
    #   ratio 0.75 -> threshold 6917529027641081855
    #   ratio 0.25 -> threshold 2305843009213693951
    #   ratio 0.3  -> threshold 2767011611056432742
    assert_true(
        sampler_ratio_sample(0.5, tid1), "tid1 shifted 0 <= 0.5 threshold"
    )
    assert_true(
        not sampler_ratio_sample(0.5, tid2), "tid2 shifted 2^62 > 0.5 threshold"
    )
    assert_true(
        sampler_ratio_sample(0.75, tid2), "tid2 shifted 2^62 <= 0.75 threshold"
    )
    assert_true(
        not sampler_ratio_sample(0.25, tid3),
        "tid3 shifted 2^61 > 0.25 threshold",
    )
    assert_true(
        sampler_ratio_sample(0.3, tid3), "tid3 shifted 2^61 <= 0.3 threshold"
    )

    # Determinism: equal trace ids always decide the same way.
    var a = sampler_ratio_sample(0.4, tid2)
    var b = sampler_ratio_sample(0.4, tid2)
    assert_true(a == b, "same trace id must decide consistently")
    assert_true(
        a
        == sampler_decide(
            TraceSampler(SAMPLER_RATIO, 0.4), tid2, Optional[Bool]()
        ),
        "sampler_decide delegates to ratio sampling for roots",
    )

    # Monotonicity: a dropped id at a lower ratio is sampled at a higher one.
    assert_true(
        not sampler_ratio_sample(0.5, tid2)
        and sampler_ratio_sample(0.75, tid2),
        "decision should be monotonic in ratio",
    )


# ═══════════════════════════════════════════════════════════════════
#  Parent inheritance
# ═══════════════════════════════════════════════════════════════════


def test_parent_inheritance() raises:
    var tid = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

    # A sampled inbound parent forces sampling even under "never".
    assert_true(
        sampler_decide(TraceSampler(SAMPLER_NEVER), tid, Optional[Bool](True)),
        "sampled parent must stay sampled under never",
    )
    # A dropped parent is not re-sampled even under "always".
    assert_true(
        not sampler_decide(
            TraceSampler(SAMPLER_ALWAYS), tid, Optional[Bool](False)
        ),
        "dropped parent must stay dropped under always",
    )
    # Ratio follows the parent too.
    assert_true(
        sampler_decide(
            TraceSampler(SAMPLER_RATIO, 0.1), tid, Optional[Bool](True)
        ),
        "sampled parent must stay sampled under ratio",
    )
    assert_true(
        not sampler_decide(
            TraceSampler(SAMPLER_RATIO, 0.9), tid, Optional[Bool](False)
        ),
        "dropped parent must stay dropped under ratio",
    )


# ═══════════════════════════════════════════════════════════════════
#  Environment configuration
# ═══════════════════════════════════════════════════════════════════


def test_env_sampler() raises:
    var env = Python.evaluate("lambda: __import__('os').environ")()
    var pop = Python.evaluate("lambda e, k: e.pop(k, None)")

    # Defaults when nothing is set.
    _ = pop(env, PythonObject("NOVA_TRACE_SAMPLER"))
    _ = pop(env, PythonObject("NOVA_TRACE_SAMPLER_ARG"))
    var dflt = sampler_from_env()
    assert_equal(dflt.kind, SAMPLER_ALWAYS, "env default kind is always")
    assert_true(dflt.ratio == 1.0, "env default ratio is 1.0")

    # Ratio policy with argument.
    _ = env.__setitem__(
        PythonObject("NOVA_TRACE_SAMPLER"), value=PythonObject(SAMPLER_RATIO)
    )
    _ = env.__setitem__(
        PythonObject("NOVA_TRACE_SAMPLER_ARG"), value=PythonObject("0.25")
    )
    var s = sampler_from_env()
    assert_equal(s.kind, SAMPLER_RATIO, "env kind should be ratio")
    assert_true(s.ratio == 0.25, "env ratio should be 0.25")

    # Invalid kind raises.
    _ = env.__setitem__(
        PythonObject("NOVA_TRACE_SAMPLER"), value=PythonObject("sometimes")
    )
    var raised = False
    try:
        _ = sampler_from_env()
    except:
        raised = True
    assert_true(raised, "invalid env kind should raise")

    # Unparsable ratio raises.
    _ = env.__setitem__(
        PythonObject("NOVA_TRACE_SAMPLER"), value=PythonObject(SAMPLER_RATIO)
    )
    _ = env.__setitem__(
        PythonObject("NOVA_TRACE_SAMPLER_ARG"), value=PythonObject("half")
    )
    raised = False
    try:
        _ = sampler_from_env()
    except:
        raised = True
    assert_true(raised, "unparsable env ratio should raise")

    # Cleanup.
    _ = pop(env, PythonObject("NOVA_TRACE_SAMPLER"))
    _ = pop(env, PythonObject("NOVA_TRACE_SAMPLER_ARG"))


# ═══════════════════════════════════════════════════════════════════
#  TraceMiddleware integration (via TestClient)
# ═══════════════════════════════════════════════════════════════════


def h_ping(req: NovaRequest) raises -> Response:
    return text("pong")


def test_middleware_never() raises:
    trace_reset()
    var app = Nova()
    var tm = TraceMiddleware(sampler=TraceSampler(SAMPLER_NEVER))
    app.add_middleware(tm.install())
    app.get("/ping", h_ping)

    var client = TestClient.from_app(app)
    var resp = client.get("/ping")
    assert_status(resp, 200)
    assert_equal(body_text(resp), "pong")

    # Dropped requests still propagate a sampled=0 traceparent.
    var tp = resp.headers.get("traceparent")
    assert_true(tp != "", "dropped request should still propagate traceparent")
    var parsed = trace_parse_traceparent(tp)
    if not parsed:
        raise Error("dropped traceparent should parse")
    assert_true(
        not parsed.value().sampled, "dropped traceparent should carry sampled=0"
    )

    # No span is recorded.
    var ndjson = trace_export_ndjson()
    assert_true(ndjson == "", "never sampler should record no spans")


def test_middleware_ratio_zero() raises:
    trace_reset()
    var app = Nova()
    var tm = TraceMiddleware(sampler=TraceSampler(SAMPLER_RATIO, 0.0))
    app.add_middleware(tm.install())
    app.get("/ping", h_ping)

    var client = TestClient.from_app(app)
    var resp = client.get("/ping")
    assert_status(resp, 200)

    var tp = resp.headers.get("traceparent")
    var parsed = trace_parse_traceparent(tp)
    if not parsed:
        raise Error("ratio-0 traceparent should parse")
    assert_true(
        not parsed.value().sampled, "ratio 0.0 should propagate sampled=0"
    )
    var ndjson = trace_export_ndjson()
    assert_true(ndjson == "", "ratio 0.0 should record no spans")


def test_middleware_parent_forced() raises:
    # sampler=never but the inbound parent sampled=1 → must record.
    trace_reset()
    var app = Nova()
    var tm = TraceMiddleware(sampler=TraceSampler(SAMPLER_NEVER))
    app.add_middleware(tm.install())
    app.get("/ping", h_ping)

    var client = TestClient.from_app(app)
    var h = HeaderMap()
    h.set(
        "traceparent",
        "00-0123456789abcdef0123456789abcdef-fedcba9876543210-01",
    )
    var resp = client.get("/ping", headers=h^)
    assert_status(resp, 200)

    var ndjson = trace_export_ndjson()
    assert_true(
        _contains(ndjson, '"parentSpanId":"fedcba9876543210"'),
        "sampled parent must be recorded even under never",
    )
    var tp = resp.headers.get("traceparent")
    var parsed = trace_parse_traceparent(tp)
    if not parsed:
        raise Error("forced traceparent should parse")
    assert_true(parsed.value().sampled, "sampled parent propagates sampled=1")


def test_middleware_parent_dropped() raises:
    # Default sampler (always) but the inbound parent sampled=0 → dropped.
    trace_reset()
    var app = Nova()
    var tm = TraceMiddleware()
    app.add_middleware(tm.install())
    app.get("/ping", h_ping)

    var client = TestClient.from_app(app)
    var h = HeaderMap()
    h.set(
        "traceparent",
        "00-0123456789abcdef0123456789abcdef-fedcba9876543210-00",
    )
    var resp = client.get("/ping", headers=h^)
    assert_status(resp, 200)

    var ndjson = trace_export_ndjson()
    assert_true(
        ndjson == "", "dropped parent must not be re-sampled under always"
    )
    var tp = resp.headers.get("traceparent")
    var parsed = trace_parse_traceparent(tp)
    if not parsed:
        raise Error("dropped traceparent should parse")
    assert_true(
        not parsed.value().sampled, "dropped parent propagates sampled=0"
    )
    # The trace id is preserved so downstream joins the same trace.
    assert_true(
        _contains(tp, "0123456789abcdef0123456789abcdef"),
        "dropped leg should continue the inbound trace id",
    )


def test_middleware_always_default() raises:
    # Default sampler keeps the original behaviour: record + sampled=1.
    trace_reset()
    var app = Nova()
    var tm = TraceMiddleware()
    app.add_middleware(tm.install())
    app.get("/ping", h_ping)

    var client = TestClient.from_app(app)
    var resp = client.get("/ping")
    assert_status(resp, 200)

    var ndjson = trace_export_ndjson()
    assert_true(
        _contains(ndjson, '"name":"HTTP GET /ping"'),
        "default sampler should record the root span",
    )
    var tp = resp.headers.get("traceparent")
    var parsed = trace_parse_traceparent(tp)
    if not parsed:
        raise Error("default traceparent should parse")
    assert_true(parsed.value().sampled, "default sampler propagates sampled=1")


# ═══════════════════════════════════════════════════════════════════
#  main
# ═══════════════════════════════════════════════════════════════════


def test_trace_id_parsing_edges() raises:
    """`_trace_id_high64` reads the left-most 8 bytes big-endian; a
    non-hex byte is an error, and a short id contributes what it has."""
    # A non-hex byte anywhere in the first 16 must raise — a silently
    # misparsed id would make inconsistent sampling across services.
    var raised = ""
    try:
        _ = sampler_ratio_sample(0.5, "0123456789abcdzz0123456789abcdef")
    except err_x:
        raised = String(err_x)
    assert_true(
        raised.find("trace id contains a non-hex character") != -1,
        "the non-hex error names the violation: " + raised,
    )

    # A short id contributes only its own digits: "0001" and
    # "0000000000000001" are the same 64-bit value.
    var short_id = sampler_ratio_sample(0.5, "0001")
    var padded = sampler_ratio_sample(0.5, "0000000000000001")
    assert_true(short_id, "value 1 shifted right stays under the threshold")
    assert_true(
        short_id == padded,
        "a short id and its zero-padded form decide identically",
    )

    # Byte order: the left-most byte is the most significant — "1000..."
    # (value 2^60) sits above the 0.25 threshold, "0001..." (value 1)
    # sits below it.
    assert_true(
        not sampler_ratio_sample(0.25, "4000000000000000"),
        "the left-most byte is high-order",
    )


def test_hex_boundary_digits() raises:
    """The hex digit-range boundaries decide, not error.

    Every run-edge byte of the two digit arms ('9' closing the decimal
    arm, 'a'/'f' opening and closing the lowercase arm) must decode to
    its numeric value: a boundary flip that pushes one of them out of
    its arm makes _hex_digit_value answer -1 and the sample raises
    instead of returning a verdict.  Upper/lowercase must also agree —
    'A' and 'a' are the same digit.
    """
    # '9' (the decimal arm's top) and 'f' (the lowercase arm's top) in
    # the high byte: value 0x90... >> 1 = 0x48... > 2^62 -> False at
    # ratio 0.5; 0xf0... >> 1 = 0x78... likewise False.
    assert_true(
        not sampler_ratio_sample(0.5, "9000000000000000"),
        "'9' decodes: 0x9000000000000000 >> 1 exceeds the 0.5 threshold",
    )
    assert_true(
        not sampler_ratio_sample(0.5, "f000000000000000"),
        "'f' decodes: 0xf000000000000000 >> 1 exceeds the 0.5 threshold",
    )
    # 'a' in the high byte decodes too, and equals its uppercase form:
    # 0xa0... >> 1 = 0x50... > 2^62 -> False, identically for 'A'.
    var lower = sampler_ratio_sample(0.5, "a000000000000000")
    var upper = sampler_ratio_sample(0.5, "A000000000000000")
    assert_true(
        not lower and lower == upper,
        "'a' and 'A' decode to the same digit (both over threshold)",
    )
    # 'F' (uppercase arm's top) likewise decodes rather than erroring.
    assert_true(
        not sampler_ratio_sample(0.5, "F000000000000000"),
        "'F' decodes: 0xF000000000000000 >> 1 exceeds the 0.5 threshold",
    )


def test_traceparent_flag_decoding() raises:
    """The flags byte's boundary digits decode to the right bit.

    `9` is the top of the digit run: a flipped digit-range end
    (the `<` of `<= 57`) pushes `9` into the letter arm where its
    value drifts by 55-48 and the sampled verdict flips for flag
    bytes only `9` carries (e.g. `09`, bit 0 set).
    """
    var tid = "4bf92f3577b34da6a3ce929d0e0e4736"
    var sid = "00f067aa0ba902b7"
    var base = "00-" + tid + "-" + sid + "-"

    var p9 = trace_parse_traceparent(base + "09")
    if not p9:
        raise Error("flags 09 should parse")
    assert_true(p9.value().sampled, "flags 09: bit 0 set -> sampled")

    var pf = trace_parse_traceparent(base + "0f")
    if not pf:
        raise Error("flags 0f should parse")
    assert_true(pf.value().sampled, "flags 0f: bit 0 set -> sampled")

    var p0 = trace_parse_traceparent(base + "00")
    if not p0:
        raise Error("flags 00 should parse")
    assert_true(not p0.value().sampled, "flags 00 -> not sampled")


def main() raises:
    var tests = List[String]()
    tests.append("test_validate")
    tests.append("test_always_never")
    tests.append("test_ratio_boundaries")
    tests.append("test_parent_inheritance")
    tests.append("test_env_sampler")
    tests.append("test_traceparent_flag_decoding")
    tests.append("test_trace_id_parsing_edges")
    tests.append("test_hex_boundary_digits")
    tests.append("test_middleware_never")
    tests.append("test_middleware_ratio_zero")
    tests.append("test_middleware_parent_forced")
    tests.append("test_middleware_parent_dropped")
    tests.append("test_middleware_always_default")

    var passed = 0
    var total = len(tests)
    for i in range(total):
        var name = tests[i]
        try:
            if name == "test_validate":
                test_validate()
            elif name == "test_always_never":
                test_always_never()
            elif name == "test_ratio_boundaries":
                test_ratio_boundaries()
            elif name == "test_parent_inheritance":
                test_parent_inheritance()
            elif name == "test_env_sampler":
                test_env_sampler()
            elif name == "test_traceparent_flag_decoding":
                test_traceparent_flag_decoding()
            elif name == "test_trace_id_parsing_edges":
                test_trace_id_parsing_edges()
            elif name == "test_hex_boundary_digits":
                test_hex_boundary_digits()
            elif name == "test_middleware_never":
                test_middleware_never()
            elif name == "test_middleware_ratio_zero":
                test_middleware_ratio_zero()
            elif name == "test_middleware_parent_forced":
                test_middleware_parent_forced()
            elif name == "test_middleware_parent_dropped":
                test_middleware_parent_dropped()
            elif name == "test_middleware_always_default":
                test_middleware_always_default()
            else:
                raise Error("unknown test: " + name)
            print("PASS: " + name)
            passed += 1
        except e:
            print("FAIL: " + name + " — " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed != total:
        raise Error("Some tests FAILED")
