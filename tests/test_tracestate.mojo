"""Tests for W3C tracestate support (nova.observability.trace).

Covers:
- tracestate parsing: valid simple / multi-tenant / multi-member headers
- tracestate validation rejects: empty, >32 members, >512 chars,
  leading/trailing/doubled commas, empty keys/values, illegal key chars,
  uppercase keys, `,`/`=` in values, over-long keys/values
- round-trip: parse -> build reproduces the header
- trace_state_upsert / trace_state_remove against the thread-local state
  (32-member and 512-char caps)
- TraceMiddleware integration: inbound tracestate pass-through, handler
  upsert/remove echoed into the response header, no header when absent,
  invalid inbound dropped, no cross-request state leak
"""

from std.collections import List, Dict
from std.python import Python

from nova.http import Response, HeaderMap

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http.responses import text
from nova.testing.client import TestClient, body_text
from nova.observability import (
    TraceState,
    TraceStateEntry,
    TraceMiddleware,
)
from nova.observability.trace.native import native_ts_pairs
from nova.observability.trace import (
    trace_parse_tracestate,
    trace_build_tracestate,
    trace_state_upsert,
    trace_state_remove,
    trace_reset,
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
            detail + ": expected " + String(expected) + ", got " + String(resp.status)
        )


def _contains(haystack: String, needle: String) -> Bool:
    return haystack.find(needle) >= 0


def _py_str(expr: String) raises -> String:
    return String(Python.evaluate("lambda: " + expr)())


def _app_with_middleware() raises -> Nova:
    trace_reset()
    var app = Nova()
    var tm = TraceMiddleware(service_name="nova")
    app.add_middleware(tm.install())
    return app^


# ═══════════════════════════════════════════════════════════════════
#  Parsing — valid
# ═══════════════════════════════════════════════════════════════════


def test_parse_single() raises:
    var parsed = trace_parse_tracestate("vendor=abc123")
    if not parsed:
        raise Error("single member should parse")
    var st = parsed.value().copy()
    assert_true(len(st.entries) == 1, "one entry expected")
    assert_equal(st.entries[0].key, "vendor")
    assert_equal(st.entries[0].value, "abc123")


def test_parse_multi_preserves_order() raises:
    var parsed = trace_parse_tracestate("a=1,b=2,c=3")
    if not parsed:
        raise Error("multi member should parse")
    var st = parsed.value().copy()
    assert_true(len(st.entries) == 3, "three entries expected")
    assert_equal(st.entries[0].key, "a")
    assert_equal(st.entries[1].key, "b")
    assert_equal(st.entries[2].key, "c")
    assert_equal(st.entries[2].value, "3")


def test_parse_tenant_key() raises:
    var parsed = trace_parse_tracestate("tenant@system=42")
    if not parsed:
        raise Error("tenant@system key should parse")
    var st = parsed.value().copy()
    assert_equal(st.entries[0].key, "tenant@system")
    assert_equal(st.entries[0].value, "42")


def test_parse_value_charset() raises:
    # Values may contain letters, digits, '_', '.', '*', '-', and spaces.
    var parsed = trace_parse_tracestate("k1=v_1.2*3-4")
    if not parsed:
        raise Error("value with special chars should parse")
    assert_equal(parsed.value().entries[0].value, "v_1.2*3-4")

    var parsed2 = trace_parse_tracestate("a=hello world")
    if not parsed2:
        raise Error("value with a space should parse (0x20 allowed)")
    assert_equal(parsed2.value().entries[0].value, "hello world")

    # Digit-leading simple key is allowed (OTel validator).
    var parsed3 = trace_parse_tracestate("3=four")
    if not parsed3:
        raise Error("digit-leading key should parse")
    assert_equal(parsed3.value().entries[0].key, "3")


def test_parse_duplicate_key_keeps_first() raises:
    var parsed = trace_parse_tracestate("a=1,a=2,b=3")
    if not parsed:
        raise Error("duplicate keys should still parse")
    var st = parsed.value().copy()
    assert_true(len(st.entries) == 2, "duplicate collapses to one entry")
    assert_equal(st.entries[0].value, "1")


# ═══════════════════════════════════════════════════════════════════
#  Parsing — invalid
# ═══════════════════════════════════════════════════════════════════


def test_parse_invalid() raises:
    # Empty.
    if trace_parse_tracestate(""):
        raise Error("empty header should be None")
    # Leading / trailing / doubled commas (empty members).
    if trace_parse_tracestate(",a=1"):
        raise Error("leading comma should be None")
    if trace_parse_tracestate("a=1,"):
        raise Error("trailing comma should be None")
    if trace_parse_tracestate("a=1,,b=2"):
        raise Error("doubled comma should be None")
    # Empty key or value.
    if trace_parse_tracestate("=v"):
        raise Error("empty key should be None")
    if trace_parse_tracestate("k="):
        raise Error("empty value should be None")
    # Illegal key characters / uppercase (W3C keys are lowercase).
    if trace_parse_tracestate("A=1"):
        raise Error("uppercase key should be None")
    if trace_parse_tracestate("a!b=1"):
        raise Error("key with '!' should be None")
    if trace_parse_tracestate("a b=1"):
        raise Error("key with space should be None")
    # Member without '='.
    if trace_parse_tracestate("a=1,noequals"):
        raise Error("member without '=' should be None")
    # '=' inside a value.
    if trace_parse_tracestate("a=1=2"):
        raise Error("value with '=' should be None")
    # Malformed tenant keys.
    if trace_parse_tracestate("tenant@=1"):
        raise Error("empty system id should be None")
    if trace_parse_tracestate("@sys=1"):
        raise Error("empty tenant id should be None")
    if trace_parse_tracestate("t@a@b=1"):
        raise Error("multiple '@' should be None")
    if trace_parse_tracestate("Tenant@sys=1"):
        raise Error("uppercase tenant id should be None")


def test_parse_limit_members() raises:
    # 33 members (one over the W3C cap of 32).
    var hdr = _py_str("','.join('k%d=%d' % (i, i) for i in range(33))")
    if trace_parse_tracestate(hdr):
        raise Error("33 members should be None")


def test_parse_limit_total_length() raises:
    var hdr = _py_str("'a=' + 'v' * 600")
    if trace_parse_tracestate(hdr):
        raise Error("header over 512 chars should be None")


def test_parse_limit_key_and_value_length() raises:
    var long_key = _py_str("'k' * 300 + '=1'")
    if trace_parse_tracestate(long_key):
        raise Error("key over 256 chars should be None")
    var long_val = _py_str("'k=' + 'v' * 300")
    if trace_parse_tracestate(long_val):
        raise Error("value over 256 chars should be None")


def test_parse_boundary_chars() raises:
    """Range-END chars: `9` tops the digit run, `z` tops the letter run.

    A flipped range end (the `<` of `<= 57` / `<= 122`) pushes one of
    them into the other class and a valid header is discarded —
    the W3C discard rule then silently drops vendor state.
    """
    var parsed = trace_parse_tracestate("z9=ab9z")
    if not parsed:
        raise Error("boundary chars z/9 should parse")
    assert_equal(parsed.value().entries[0].key, "z9",
        "the z-initial key survives")
    assert_equal(parsed.value().entries[0].value, "ab9z",
        "9/z inside key and value survive")

    var parsed2 = trace_parse_tracestate("az=vz")
    if not parsed2:
        raise Error("a z-tailed key should parse")
    assert_equal(parsed2.value().entries[0].key, "az",
        "z at a continuation position survives")

    var parsed3 = trace_parse_tracestate("z9@sys=1")
    if not parsed3:
        raise Error("a z-initial tenant should parse")
    assert_equal(parsed3.value().entries[0].key, "z9@sys",
        "z tops the tenant first-char class too")


def test_parse_length_caps_inclusive() raises:
    """Every W3C cap is INCLUSIVE: exactly-at-cap input parses.

    key/value 256, tenant 127, system 14, header 512, 32 members —
    a flipped `>` -> `>=` on any cap rejects the legal boundary,
    and real vendor state (256-char otel keys are common) drops.
    """
    var k256 = _py_str("'z' * 256 + '=1'")
    var p1 = trace_parse_tracestate(k256)
    if not p1:
        raise Error("a 256-char key parses (cap inclusive)")

    var v256 = _py_str("'k=' + 'v' * 256")
    var p2 = trace_parse_tracestate(v256)
    if not p2:
        raise Error("a 256-char value parses (cap inclusive)")

    var t127 = _py_str("'a' * 127 + '@sys=1'")
    var p3 = trace_parse_tracestate(t127)
    if not p3:
        raise Error("a 127-char tenant parses (cap inclusive)")

    var s14 = _py_str("'t@' + 'z' * 14 + '=1'")
    var p4 = trace_parse_tracestate(s14)
    if not p4:
        raise Error("a 14-char system parses (cap inclusive)")

    var hdr512 = _py_str("'z' * 256 + '=' + 'v' * 255")
    var p5 = trace_parse_tracestate(hdr512)
    if not p5:
        raise Error("a 512-char header parses (cap inclusive)")

    var m32 = _py_str("','.join('k%d=1' % i for i in range(32))")
    var p6 = trace_parse_tracestate(m32)
    if not p6:
        raise Error("exactly 32 members parse (cap inclusive)")
    assert_true(len(p6.value().entries) == 32, "all 32 land")


def test_upsert_replace_keeps_position() raises:
    """Replacing an existing key keeps its slot — including slot 0.

    The index-of guard decides replace-vs-append; a flipped `>= 0`
    sends the FIRST key down the append path, duplicating it.
    """
    trace_reset()
    _ = trace_state_upsert("a", "1")
    _ = trace_state_upsert("b", "2")
    _ = trace_state_upsert("a", "9")
    var pairs = native_ts_pairs()
    assert_true(len(pairs) == 4, "still two members, got " + String(len(pairs)))
    assert_equal(String(pairs[0]), "a", "slot 0 still the first key")
    assert_equal(String(pairs[1]), "9", "slot 0 carries the new value")
    assert_equal(String(pairs[2]), "b", "the other key is untouched")
    trace_reset()

# ═══════════════════════════════════════════════════════════════════
#  Building
# ═══════════════════════════════════════════════════════════════════


def test_build_roundtrip() raises:
    var parsed = trace_parse_tracestate("a=1,b=2")
    if not parsed:
        raise Error("roundtrip input should parse")
    var rebuilt = trace_build_tracestate(parsed.value().copy())
    assert_equal(rebuilt, "a=1,b=2")


def test_build_manual() raises:
    var st = TraceState()
    st.entries.append(TraceStateEntry("x", "9"))
    st.entries.append(TraceStateEntry("tenant@sys", "v"))
    var out = trace_build_tracestate(st)
    assert_equal(out, "x=9,tenant@sys=v")


# ═══════════════════════════════════════════════════════════════════
#  trace_state_upsert / trace_state_remove (thread-local, no middleware)
# ═══════════════════════════════════════════════════════════════════


def test_upsert_remove_api() raises:
    trace_reset()
    assert_true(trace_state_remove("nope") == False, "remove on empty state -> False")
    assert_true(trace_state_upsert("a", "1"), "first upsert")
    assert_true(trace_state_upsert("b", "2"), "second upsert")
    assert_true(trace_state_upsert("a", "9"), "replace existing value")
    assert_true(trace_state_remove("b"), "remove existing key")
    assert_true(trace_state_remove("b") == False, "removing again -> False")


def test_upsert_member_cap() raises:
    trace_reset()
    # 32 distinct members fit; the 33rd is rejected.
    for i in range(32):
        var k = "k" + String(i)
        if not trace_state_upsert(k, "1"):
            raise Error("member " + String(i) + " should fit")
    assert_true(trace_state_upsert("extra", "1") == False, "33rd member rejected")


def test_upsert_replace_under_cap() raises:
    """Replacing an existing key is allowed even at 32 members.

    The replace short-circuit skips the member-count check: a
    full state still accepts a new VALUE for an old key (no new
    member is created). A flipped guard makes the replace fall
    into the cap check and wrongly refuse it.
    """
    trace_reset()
    for i in range(32):
        var k = "k" + String(i)
        if not trace_state_upsert(k, "1"):
            raise Error("member " + String(i) + " should fit")
    assert_true(trace_state_upsert("k0", "9"),
        "replacing k0 at a full state still works")
    var pairs = native_ts_pairs()
    assert_true(len(pairs) == 64, "still 32 members")
    assert_equal(String(pairs[1]), "9", "k0 carries the new value")
    trace_reset()


def test_upsert_512_boundary() raises:
    """A new member that brings the header to EXACTLY 512 is accepted.

    The cap is inclusive on the upsert path too: `new_len > 512`
    flipped to `>=` rejects the legal boundary.
    """
    trace_reset()
    _ = trace_state_upsert("abc", _py_str("'v' * 253"))
    var ser = 257
    var k = _py_str("'w' * 252")
    assert_true(trace_state_upsert(k, "x"),
        "257 + 1 + 252 + 1 + 1 == 512 exactly: accepted")
    trace_reset()


def test_upsert_total_length_cap() raises:
    trace_reset()
    # First member at 510 chars ("a=" + 508 v's) is under the 512 cap...
    var long_val = _py_str("'v' * 508")
    assert_true(trace_state_upsert("a", long_val), "near-cap member fits")
    # ...a second member would push the total past 512 -> rejected.
    assert_true(trace_state_upsert("b", "1") == False, "overflowing member rejected")


# ═══════════════════════════════════════════════════════════════════
#  TraceMiddleware integration
# ═══════════════════════════════════════════════════════════════════


def h_ping(req: NovaRequest) raises -> Response:
    return text("pong")


def h_annotate(req: NovaRequest) raises -> Response:
    if not trace_state_upsert("nova", "2"):
        raise Error("upsert should succeed inside handler")
    return text("ok")


def h_replace(req: NovaRequest) raises -> Response:
    if not trace_state_upsert("a", "9"):
        raise Error("replace should succeed inside handler")
    return text("ok")


def h_remove_b(req: NovaRequest) raises -> Response:
    _ = trace_state_remove("b")
    return text("ok")


def test_middleware_pass_through() raises:
    var app = _app_with_middleware()
    app.get("/ping", h_ping)
    var client = TestClient.from_app(app)
    var h = HeaderMap()
    h.set("tracestate", "vendor=abc,tenant@sys=1")
    var resp = client.get("/ping", headers=h^)
    assert_status(resp, 200)
    var ts = resp.headers.get("tracestate")
    assert_equal(ts, "vendor=abc,tenant@sys=1")


def test_middleware_upsert_echo() raises:
    var app = _app_with_middleware()
    app.get("/ping", h_annotate)
    var client = TestClient.from_app(app)
    var h = HeaderMap()
    h.set("tracestate", "vendor=abc")
    var resp = client.get("/ping", headers=h^)
    assert_status(resp, 200)
    var ts = resp.headers.get("tracestate")
    assert_equal(ts, "vendor=abc,nova=2")


def test_middleware_replace_existing() raises:
    var app = _app_with_middleware()
    app.get("/ping", h_replace)
    var client = TestClient.from_app(app)
    var h = HeaderMap()
    h.set("tracestate", "a=1,b=2")
    var resp = client.get("/ping", headers=h^)
    assert_status(resp, 200)
    var ts = resp.headers.get("tracestate")
    assert_equal(ts, "a=9,b=2")


def test_middleware_remove_echo() raises:
    var app = _app_with_middleware()
    app.get("/ping", h_remove_b)
    var client = TestClient.from_app(app)
    var h = HeaderMap()
    h.set("tracestate", "a=1,b=2")
    var resp = client.get("/ping", headers=h^)
    assert_status(resp, 200)
    var ts = resp.headers.get("tracestate")
    assert_equal(ts, "a=1")


def test_middleware_no_inbound_no_header() raises:
    var app = _app_with_middleware()
    app.get("/ping", h_ping)
    var client = TestClient.from_app(app)
    var h = HeaderMap()
    var resp = client.get("/ping", headers=h^)
    assert_status(resp, 200)
    var ts = resp.headers.get("tracestate")
    assert_equal(ts, "", "no inbound tracestate -> no response header")


def test_middleware_invalid_inbound_dropped() raises:
    var app = _app_with_middleware()
    app.get("/ping", h_ping)
    var client = TestClient.from_app(app)
    var h = HeaderMap()
    h.set("tracestate", "bad==value")
    var resp = client.get("/ping", headers=h^)
    assert_status(resp, 200)
    var ts = resp.headers.get("tracestate")
    assert_equal(ts, "", "invalid inbound tracestate -> dropped")


def test_middleware_state_does_not_leak() raises:
    # Two requests on the same app/thread: the first carries state, the
    # second must not see it (per-request reset of the thread-local store).
    var app = _app_with_middleware()
    app.get("/ping", h_ping)
    var client = TestClient.from_app(app)

    var h1 = HeaderMap()
    h1.set("tracestate", "vendor=abc")
    var r1 = client.get("/ping", headers=h1^)
    assert_equal(r1.headers.get("tracestate"), "vendor=abc")

    var h2 = HeaderMap()
    var r2 = client.get("/ping", headers=h2^)
    assert_equal(r2.headers.get("tracestate"), "", "state must not leak between requests")


# ═══════════════════════════════════════════════════════════════════
#  main
# ═══════════════════════════════════════════════════════════════════


def main() raises:
    var tests = List[String]()
    tests.append("test_parse_single")
    tests.append("test_parse_multi_preserves_order")
    tests.append("test_parse_tenant_key")
    tests.append("test_parse_value_charset")
    tests.append("test_parse_duplicate_key_keeps_first")
    tests.append("test_parse_invalid")
    tests.append("test_parse_limit_members")
    tests.append("test_parse_limit_total_length")
    tests.append("test_parse_limit_key_and_value_length")
    tests.append("test_parse_boundary_chars")
    tests.append("test_parse_length_caps_inclusive")
    tests.append("test_upsert_replace_keeps_position")
    tests.append("test_build_roundtrip")
    tests.append("test_build_manual")
    tests.append("test_upsert_remove_api")
    tests.append("test_upsert_member_cap")
    tests.append("test_upsert_replace_under_cap")
    tests.append("test_upsert_512_boundary")
    tests.append("test_upsert_total_length_cap")
    tests.append("test_middleware_pass_through")
    tests.append("test_middleware_upsert_echo")
    tests.append("test_middleware_replace_existing")
    tests.append("test_middleware_remove_echo")
    tests.append("test_middleware_no_inbound_no_header")
    tests.append("test_middleware_invalid_inbound_dropped")
    tests.append("test_middleware_state_does_not_leak")

    var passed = 0
    var total = len(tests)
    for i in range(total):
        var name = tests[i]
        try:
            if name == "test_parse_single":
                test_parse_single()
            elif name == "test_parse_multi_preserves_order":
                test_parse_multi_preserves_order()
            elif name == "test_parse_tenant_key":
                test_parse_tenant_key()
            elif name == "test_parse_value_charset":
                test_parse_value_charset()
            elif name == "test_parse_duplicate_key_keeps_first":
                test_parse_duplicate_key_keeps_first()
            elif name == "test_parse_invalid":
                test_parse_invalid()
            elif name == "test_parse_limit_members":
                test_parse_limit_members()
            elif name == "test_parse_limit_total_length":
                test_parse_limit_total_length()
            elif name == "test_parse_limit_key_and_value_length":
                test_parse_limit_key_and_value_length()
            elif name == "test_parse_boundary_chars":
                test_parse_boundary_chars()
            elif name == "test_parse_length_caps_inclusive":
                test_parse_length_caps_inclusive()
            elif name == "test_upsert_replace_keeps_position":
                test_upsert_replace_keeps_position()
            elif name == "test_build_roundtrip":
                test_build_roundtrip()
            elif name == "test_build_manual":
                test_build_manual()
            elif name == "test_upsert_remove_api":
                test_upsert_remove_api()
            elif name == "test_upsert_member_cap":
                test_upsert_member_cap()
            elif name == "test_upsert_replace_under_cap":
                test_upsert_replace_under_cap()
            elif name == "test_upsert_512_boundary":
                test_upsert_512_boundary()
            elif name == "test_upsert_total_length_cap":
                test_upsert_total_length_cap()
            elif name == "test_middleware_pass_through":
                test_middleware_pass_through()
            elif name == "test_middleware_upsert_echo":
                test_middleware_upsert_echo()
            elif name == "test_middleware_replace_existing":
                test_middleware_replace_existing()
            elif name == "test_middleware_remove_echo":
                test_middleware_remove_echo()
            elif name == "test_middleware_no_inbound_no_header":
                test_middleware_no_inbound_no_header()
            elif name == "test_middleware_invalid_inbound_dropped":
                test_middleware_invalid_inbound_dropped()
            elif name == "test_middleware_state_does_not_leak":
                test_middleware_state_does_not_leak()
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
