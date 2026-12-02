"""Tests for Nova built-in middlewares.

Tests CORS, Logger, Recovery, RateLimit, RequestID middlewares
in isolation and in combination via TestClient.
"""

from std.collections import List
from std.python import Python, PythonObject
from json import loads
from nova.http import Response, HeaderMap

from nova.core.request import NovaRequest
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.app import Nova
from nova.http.responses import text
from nova.testing.client import TestClient, body_text
from nova.middlewares.cors import CORSMiddleware, CorsConfig
from nova.middlewares.logger import LoggerMiddleware, LOG_LEVEL_INFO
from nova.middlewares.recovery import RecoveryMiddleware
from nova.middlewares.legacy_errors import LegacyErrorBodiesMiddleware
from nova.http.problem import problem, validation_problem
from nova.middlewares.ratelimit import (
    STRIPES,
    CELL_STRIDE,
    SLOT_LAST,
    SLOT_TOKENS,
    RateLimitMiddleware,
    _alloc_cell,
    _bucket_for,
    _bucket_slot,
    _cell_store_i64,
    _client_hash,
    _take_token,
)
from nova.middlewares.requestid import RequestIDMiddleware
from nova.security.headers import (
    SecurityHeadersConfig,
    SecurityHeadersMiddleware,
)


# ── Helpers ──────────────────────────────────────────────────────────────

def assert_true(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


def _from(forwarded_for: String) raises -> HeaderMap:
    """A request header set claiming one forwarded client address."""
    var h = HeaderMap()
    h.set("X-Forwarded-For", forwarded_for)
    return h^


def assert_eq_str(a: String, b: String, msg: String) raises:
    if a != b:
        raise Error(
            "FAIL: " + msg + " (expected '" + b + "', got '" + a + "')"
        )


def assert_contains(s: String, sub: String, msg: String) raises:
    if not _has_substring(s, sub):
        raise Error("FAIL: " + msg + " (missing '" + sub + "' in '" + s + "')")


def _has_substring(s: String, sub: String) -> Bool:
    var sn = s.byte_length()
    var subn = sub.byte_length()
    if subn > sn or subn == 0:
        return subn == 0
    var sp = s.unsafe_ptr()
    var sbp = sub.unsafe_ptr()
    for i in range(sn - subn + 1):
        var matched = True
        for j in range(subn):
            if sp.unsafe_offset(i + j)[] != sbp.unsafe_offset(j)[]:
                matched = False
                break
        if matched:
            return True
    return False


def _body_str(resp: Response) -> String:
    var out = String("")
    for i in range(len(resp.body)):
        out += chr(Int(resp.body[i]))
    return out^


def _cors_headers(origin: String, acrm: String = "") raises -> HeaderMap:
    """Build HeaderMap with CORS preflight headers."""
    var h = HeaderMap()
    h.set("Origin", origin)
    if acrm != "":
        h.set("Access-Control-Request-Method", acrm)
    return h^


# ── Handlers ─────────────────────────────────────────────────────────────

def _ok(req: NovaRequest) raises -> Response:
    return text("ok", 200)


def _crash(req: NovaRequest) raises -> Response:
    raise Error("simulated crash")


def _crash_ctrl(req: NovaRequest) raises -> Response:
    """Raise a detail containing a rare control byte (< 32, not \t/\n/\r)."""
    raise Error("boom" + chr(1) + "end")




def _doc_bytes(doc: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in doc.as_bytes():
        out.append(b)
    return out^


def _problem_resp(req: NovaRequest) raises -> Response:
    """A framework-shaped 409 problem document."""
    var doc = problem(409, "conflicting state").to_json()
    var resp = Response(status=409, body=_doc_bytes(doc))
    resp.headers.set("Content-Type", "application/problem+json")
    return resp^


def _problem_validation_resp(req: NovaRequest) raises -> Response:
    """A 422 validation problem whose detail is the errors array."""
    var errs = List[String]()
    errs.append("name: required")
    errs.append("age: must be positive")
    var doc = validation_problem(errs).to_json()
    var resp = Response(status=422, body=_doc_bytes(doc))
    resp.headers.set("Content-Type", "application/problem+json")
    return resp^

# ── Test: CorsConfig ─────────────────────────────────────────────────────

def test_cors_config_default() raises:
    var cfg = CorsConfig()
    assert_true(len(cfg.allowed_origins) == 0, "default no origins")
    assert_true(len(cfg.allowed_methods) == 3, "default 3 methods")
    assert_true(not cfg.allow_credentials, "default no creds")
    print("[PASS] cors_config_default")


def test_cors_config_permissive() raises:
    var cfg = CorsConfig.permissive()
    assert_true(cfg.allowed_origins[0] == "*", "permissive wildcard")
    print("[PASS] cors_config_permissive")


# ── Test: CORSMiddleware ─────────────────────────────────────────────────

def test_cors_preflight_permissive() raises:
    var app = Nova()
    var cors = CORSMiddleware.permissive()
    app.add_middleware(cors.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    var h = _cors_headers("https://example.com", "POST")
    var resp = client.options("/hi", headers=h^)
    assert_true(resp.status == 204, "preflight → 204")
    var ao = String(resp.headers.get("Access-Control-Allow-Origin"))
    assert_eq_str(ao, "*", "preflight Allow-Origin")
    var am = String(resp.headers.get("Access-Control-Allow-Methods"))
    assert_true(am != "", "preflight Allow-Methods")
    print("[PASS] cors_preflight_permissive")


def test_cors_normal_request_permissive() raises:
    var app = Nova()
    var cors = CORSMiddleware.permissive()
    app.add_middleware(cors.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    var h = _cors_headers("https://example.com")
    var resp = client.get("/hi", headers=h^)
    assert_true(resp.status == 200, "normal → 200")
    var ao = String(resp.headers.get("Access-Control-Allow-Origin"))
    assert_eq_str(ao, "*", "normal Allow-Origin")
    print("[PASS] cors_normal_request_permissive")


def test_cors_custom_origin_allowed() raises:
    var cfg = CorsConfig()
    cfg.allowed_origins.append("https://myapp.com")
    var cors = CORSMiddleware(cfg^)
    var app = Nova()
    app.add_middleware(cors.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    var h = _cors_headers("https://myapp.com")
    var resp = client.get("/hi", headers=h^)
    assert_true(resp.status == 200, "allowed origin → 200")
    var ao = String(resp.headers.get("Access-Control-Allow-Origin"))
    assert_eq_str(ao, "https://myapp.com", "echoed origin")
    print("[PASS] cors_custom_origin_allowed")


def test_cors_custom_origin_denied() raises:
    var cfg = CorsConfig()
    cfg.allowed_origins.append("https://myapp.com")
    var cors = CORSMiddleware(cfg^)
    var app = Nova()
    app.add_middleware(cors.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    var h = _cors_headers("https://evil.com")
    var resp = client.get("/hi", headers=h^)
    assert_true(resp.status == 200, "denied still reaches handler")
    var ao = String(resp.headers.get("Access-Control-Allow-Origin"))
    assert_eq_str(ao, "", "denied no Allow-Origin")
    print("[PASS] cors_custom_origin_denied")


def test_cors_preflight_denied_origin() raises:
    var cfg = CorsConfig()
    cfg.allowed_origins.append("https://myapp.com")
    var cors = CORSMiddleware(cfg^)
    var app = Nova()
    app.add_middleware(cors.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    var h = _cors_headers("https://evil.com", "POST")
    var resp = client.options("/hi", headers=h^)
    assert_true(resp.status == 403, "denied preflight → 403")
    print("[PASS] cors_preflight_denied_origin")


# ── Test: LoggerMiddleware ───────────────────────────────────────────────

def test_logger_basic() raises:
    var app = Nova()
    var logger = LoggerMiddleware("[nova]", LOG_LEVEL_INFO)
    app.add_middleware(logger.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)
    var resp = client.get("/hi")
    assert_true(resp.status == 200, "logger → 200")
    print("[PASS] logger_basic")


def test_logger_custom_prefix() raises:
    var logger = LoggerMiddleware("[myapi]", 0)
    var app = Nova()
    app.add_middleware(logger.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)
    var resp = client.get("/hi")
    assert_true(resp.status == 200, "custom logger → 200")
    print("[PASS] logger_custom_prefix")


def test_logger_development() raises:
    var logger = LoggerMiddleware.development()
    var app = Nova()
    app.add_middleware(logger.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)
    var resp = client.get("/hi")
    assert_true(resp.status == 200, "dev logger → 200")
    print("[PASS] logger_development")


# ── Test: RecoveryMiddleware ─────────────────────────────────────────────

def test_recovery_catches() raises:
    var recovery = RecoveryMiddleware(False, False)
    var app = Nova()
    app.add_middleware(recovery.install())
    app.get("/crash", _crash)
    var client = TestClient.from_app(app)
    var resp = client.get("/crash")
    assert_true(resp.status == 500, "recovery → 500")
    assert_contains(_body_str(resp), "Internal Server Error", "recovery body")
    print("[PASS] recovery_catches")


def test_recovery_ok_passthrough() raises:
    var recovery = RecoveryMiddleware(False, False)
    var app = Nova()
    app.add_middleware(recovery.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)
    var resp = client.get("/hi")
    assert_true(resp.status == 200, "recovery ok → 200")
    print("[PASS] recovery_ok_passthrough")


def test_recovery_include_detail() raises:
    var recovery = RecoveryMiddleware(True, False)
    var app = Nova()
    app.add_middleware(recovery.install())
    app.get("/crash", _crash)
    var client = TestClient.from_app(app)
    var resp = client.get("/crash")
    assert_true(resp.status == 500, "detail → 500")
    assert_contains(_body_str(resp), "detail", "includes detail")
    print("[PASS] recovery_include_detail")


def test_recovery_ctrl_detail_escapes() raises:
    """Rare control bytes (< 32, not \t/\n/\r) in detail escape to one
    ``\\uXXXX`` so the response body stays valid JSON.

    Regression: the c<32 branch appended ``"\\u" + _hex4(c)`` while
    _hex4 already emits the ``\\u`` prefix, producing invalid
    ``\\u\\uXXXX`` escapes for bytes like \\x01.  The real-parse
    round-trip below fails on the old code.
    """
    var recovery = RecoveryMiddleware(True, False)
    var app = Nova()
    app.add_middleware(recovery.install())
    app.get("/ctrl", _crash_ctrl)
    var client = TestClient.from_app(app)
    var resp = client.get("/ctrl")
    assert_true(resp.status == 500, "ctrl detail → 500")
    var body = _body_str(resp)
    # Real parse: a "\\u\\u0001" escape makes json.loads raise.
    var val = loads(body)
    # The body is a problem document now (V2-01): the title carries what
    # the old "error" field said, and the detail is where escaping
    # still has to survive.
    assert_true(
        val["type"].string_value() == "about:blank", "problem type"
    )
    assert_true(
        val["title"].string_value() == "Internal Server Error",
        "title replaces the old error field",
    )
    assert_true(
        val["detail"].string_value() == "boom" + chr(1) + "end",
        "control byte round-trips byte-exact through the escape",
    )
    print("[PASS] recovery_ctrl_detail_escapes")


# ── Test: RateLimitMiddleware ────────────────────────────────────────────

def test_ratelimit_allows() raises:
    var rl = RateLimitMiddleware(rate=100000, burst=100000)
    var app = Nova()
    app.add_middleware(rl.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    for _ in range(10):
        var resp = client.get("/hi")
        assert_true(resp.status == 200, "rl pass")
    print("[PASS] ratelimit_allows")


def test_ratelimit_tight_burst() raises:
    # rate=1 on purpose: the burst cap is what is under test, and a
    # large rate would spend its refill covering it up.
    var rl = RateLimitMiddleware(rate=1, burst=2)
    var app = Nova()
    app.add_middleware(rl.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    var passed = 0
    var blocked = 0
    for _ in range(10):
        var resp = client.get("/hi")
        if resp.status == 200:
            passed += 1
        elif resp.status == 429:
            blocked += 1

    assert_true(blocked > 0, "tight burst blocks: " + String(blocked))
    assert_true(passed >= 1, "tight burst passes: " + String(passed))
    print("[PASS] ratelimit_tight_burst (" + String(passed) + "/" + String(blocked) + ")")


def test_ratelimit_rate_sets_the_refill_speed() raises:
    """`rate` decides how fast tokens come back — it used to be inert.

    Driven through `_take_token` with a hand-made clock instead of a
    `sleep`: one second apart, rate=1 gives back one token and rate=10
    gives back the whole burst.  That difference *is* the completion
    criterion: before this change, changing `rate` changed nothing at all.
    """
    var slow_cell = _alloc_cell(STRIPES * CELL_STRIDE)
    _cell_store_i64(slow_cell, _bucket_slot(0, SLOT_TOKENS), Int64(0))
    _cell_store_i64(slow_cell, _bucket_slot(0, SLOT_LAST), Int64(1_000_000_000))
    var slow = 0
    for _ in range(5):
        if _take_token(slow_cell, 0, Int64(2_000_000_000), 1, 3):
            slow += 1

    var fast_cell = _alloc_cell(STRIPES * CELL_STRIDE)
    _cell_store_i64(fast_cell, _bucket_slot(0, SLOT_TOKENS), Int64(0))
    _cell_store_i64(fast_cell, _bucket_slot(0, SLOT_LAST), Int64(1_000_000_000))
    var fast = 0
    for _ in range(5):
        if _take_token(fast_cell, 0, Int64(2_000_000_000), 10, 3):
            fast += 1

    assert_true(slow == 1, "one second at rate=1 gives back one token: " + String(slow))
    assert_true(fast == 3, "rate=10 refills the whole burst in the same second: " + String(fast))
    print("[PASS] ratelimit_rate_sets_the_refill_speed")


def test_ratelimit_default_429_is_a_problem_document() raises:
    """The default body is a problem document, and Content-Type says so.

    ``docs/rate-limiting.md`` used to describe the default body as
    ``{"error":"Too Many Requests"}`` served as ``application/json`` —
    neither was true. Both halves are pinned here so the doc and the code
    cannot drift apart again silently.
    """
    var rl = RateLimitMiddleware(rate=1, burst=1)
    var app = Nova()
    app.add_middleware(rl.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    var seen = False
    for _ in range(10):
        var resp = client.get("/hi")
        if resp.status != 429:
            continue
        seen = True
        assert_true(
            String(resp.headers.get("Content-Type")) == "application/problem+json",
            "default body is a problem document: "
            + String(resp.headers.get("Content-Type")),
        )
        assert_true(
            _body_str(resp).find('"status":429') != -1,
            "body carries the status: " + _body_str(resp),
        )
        assert_true(
            String(resp.headers.get("Retry-After")) == "1",
            "Retry-After rides along",
        )
        break
    assert_true(seen, "burst=1 must block within ten requests")
    print("[PASS] ratelimit_default_429_is_a_problem_document")


def test_ratelimit_custom_message_stays_plain_json() raises:
    """A caller-supplied body is not a problem document, and is not typed as one.

    The middleware decides by comparing the body against the default, so a
    custom ``message`` must come out verbatim as ``application/json`` —
    never as ``application/problem+json``.
    """
    var rl = RateLimitMiddleware(rate=1, burst=1, message='{"error":"slow down"}')
    var app = Nova()
    app.add_middleware(rl.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    var seen = False
    for _ in range(10):
        var resp = client.get("/hi")
        if resp.status != 429:
            continue
        seen = True
        assert_true(
            String(resp.headers.get("Content-Type"))
            == "application/json; charset=utf-8",
            "custom body is plain JSON: " + String(resp.headers.get("Content-Type")),
        )
        assert_true(
            _body_str(resp) == '{"error":"slow down"}',
            "custom body is sent verbatim: " + _body_str(resp),
        )
        break
    assert_true(seen, "burst=1 must block within ten requests")
    print("[PASS] ratelimit_custom_message_stays_plain_json")


def test_ratelimit_per_client_table_outgrows_the_old_64() raises:
    """Distinct clients keep distinct buckets — the 64-slot table lost that.

    At 64 stripes, past ~64 concurrently active clients a newcomer found
    every probe taken and was handed the base slot, evicting its tenant —
    and an eviction *restocks* the bucket, so both clients got a full
    quota back instead of the one they had just spent. Per-client limiting
    quietly stopped limiting. This walks 200 synthetic clients through
    `_bucket_for` and counts how many distinct stripes they occupy; with
    64 stripes the answer cannot exceed 64, so the bar below fails at the
    old size and passes at the current one.
    """
    var cell = _alloc_cell(STRIPES * CELL_STRIDE)
    var shared = 0
    for i in range(200):
        var key_i = _client_hash("10.0." + String(i // 256) + "." + String(i % 256))
        var stripe_i = _bucket_for(cell, key_i, Int64(0), 1)
        var collided = False
        for j in range(i):
            var key_j = _client_hash("10.0." + String(j // 256) + "." + String(j % 256))
            if _bucket_for(cell, key_j, Int64(0), 1) == stripe_i:
                collided = True
                break
        if collided:
            shared += 1
    var distinct = 200 - shared
    assert_true(
        distinct >= 150,
        "200 clients occupy >= 150 distinct buckets (a 64-slot table caps at 64): "
        + String(distinct),
    )
    print(
        "[PASS] ratelimit_per_client_table_outgrows_the_old_64 ("
        + String(distinct)
        + "/200 distinct)"
    )


def test_ratelimit_default_is_one_bucket_for_everyone() raises:
    """The default still spends one bucket — per-client is the opt-in."""
    var rl = RateLimitMiddleware(rate=1, burst=1)
    var app = Nova()
    var proxies = List[String]()
    proxies.append("127.0.0.1")
    app.set_trusted_proxies(proxies^)
    app.add_middleware(rl.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    assert_true(
        client.get("/hi", headers=_from("1.1.1.1")).status == 200,
        "first request spends the token",
    )
    assert_true(
        client.get("/hi", headers=_from("2.2.2.2")).status == 429,
        "any other client finds it empty",
    )
    print("[PASS] ratelimit_default_is_one_bucket_for_everyone")


def test_ratelimit_per_client_buckets() raises:
    """With ``per_client=True``, the client address picks whose bucket is spent."""
    var rl = RateLimitMiddleware(rate=1, burst=1, per_client=True)
    var app = Nova()
    var proxies = List[String]()
    proxies.append("127.0.0.1")
    app.set_trusted_proxies(proxies^)
    app.add_middleware(rl.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    assert_true(
        client.get("/hi", headers=_from("1.1.1.1")).status == 200,
        "1.1.1.1's bucket starts full",
    )
    assert_true(
        client.get("/hi", headers=_from("1.1.1.1")).status == 429,
        "1.1.1.1 has spent its token",
    )
    assert_true(
        client.get("/hi", headers=_from("2.2.2.2")).status == 200,
        "2.2.2.2 has a bucket of its own",
    )
    print("[PASS] ratelimit_per_client_buckets")


# ── Test: RequestIDMiddleware ────────────────────────────────────────────

def test_requestid_echo() raises:
    var rid = RequestIDMiddleware()
    var app = Nova()
    app.add_middleware(rid.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)
    var resp = client.get("/hi")
    assert_true(resp.status == 200, "rid → 200")
    var rid_v = String(resp.headers.get("X-Request-ID"))
    assert_true(rid_v != "", "X-Request-ID present")
    assert_true(rid_v.startswith("req-"), "starts with req-")
    print("[PASS] requestid_echo")


def test_requestid_passthrough() raises:
    var rid = RequestIDMiddleware()
    var app = Nova()
    app.add_middleware(rid.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    var h = HeaderMap()
    h.set("X-Request-ID", "abc-123-trace")
    var resp = client.get("/hi", headers=h^)
    var rid_v = String(resp.headers.get("X-Request-ID"))
    assert_eq_str(rid_v, "abc-123-trace", "passthrough")
    print("[PASS] requestid_passthrough")


def test_requestid_custom_header() raises:
    var rid = RequestIDMiddleware("X-Correlation-Id", True, "req-")
    var app = Nova()
    app.add_middleware(rid.install())
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)
    var resp = client.get("/hi")
    var rid_v = String(resp.headers.get("X-Correlation-Id"))
    assert_true(rid_v != "", "custom header present")
    print("[PASS] requestid_custom_header")


# ── Test: Composition ────────────────────────────────────────────────────

def _seen_store() raises -> PythonObject:
    """The capture list lives on ``sys`` — Mojo has no module globals."""
    var sys_mod = Python.import_module("sys")
    try:
        return sys_mod._nova_rid_seen
    except:
        var lst = Python.list()
        sys_mod._nova_rid_seen = lst
        return lst


def _probe_handler(req: NovaRequest) raises -> Response:
    var seen = _seen_store()
    _ = seen.append(PythonObject(req.state.get("request_id", "")))
    return text("ok")


def test_requestid_prefix_generation_and_state() raises:
    """The prefix lands on every generated id, an id can be switched
    off, and handlers read the id back out of req.state."""
    Python.import_module("sys")._nova_rid_seen = Python.list()
    var rid = RequestIDMiddleware("X-Request-ID", True, "req-")
    var app = Nova()
    app.add_middleware(rid.install())
    app.get("/hi", _probe_handler)
    var client = TestClient.from_app(app)
    var resp = client.get("/hi")
    var rid_v = String(resp.headers.get("X-Request-ID"))
    assert_true(rid_v.find("req-") == 0, "generated id carries the prefix")
    var rest = String(rid_v[byte=4:])
    assert_true(
        _all_hex(rest) and rest.byte_length() > 0,
        "the tail is trimmed, nonempty hex",
    )
    var g_seen = _seen_store()
    var seen = String(g_seen.__getitem__(Python.int(0)))
    assert_true(
        Int(py=g_seen.__len__()) == 1 and seen == rid_v,
        "the handler sees the same id in req.state, got '" + seen + "'",
    )

    var off = RequestIDMiddleware("X-Request-ID", False, "req-")
    var app2 = Nova()
    app2.add_middleware(off.install())
    app2.get("/hi", _ok)
    var client2 = TestClient.from_app(app2)
    var resp2 = client2.get("/hi")
    assert_true(
        String(resp2.headers.get("X-Request-ID")) == "",
        "generation off and no inbound means no id at all",
    )


def _all_hex(s: String) -> Bool:
    var hex_chars = "0123456789abcdef"
    for i in range(s.byte_length()):
        var found = False
        var c = s.unsafe_ptr()[unsafe_offset=i]
        for j in range(16):
            if c == hex_chars.unsafe_ptr()[unsafe_offset=j]:
                found = True
                break
        if not found:
            return False
    return True


def test_composition_basic() raises:
    var app = Nova()

    var rid = RequestIDMiddleware()
    app.add_middleware(rid.install())

    var recovery = RecoveryMiddleware(False, False)
    app.add_middleware(recovery.install())

    var logger = LoggerMiddleware("[nova]", LOG_LEVEL_INFO)
    app.add_middleware(logger.install())

    var cors = CORSMiddleware.permissive()
    app.add_middleware(cors.install())

    var rl = RateLimitMiddleware(rate=100000, burst=100000)
    app.add_middleware(rl.install())

    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    var resp = client.get("/hi")
    assert_true(resp.status == 200, "composition → 200")
    var rid_v = String(resp.headers.get("X-Request-ID"))
    assert_true(rid_v != "", "composition rid")
    print("[PASS] composition_basic")


def _csp_config(csp: String) raises -> SecurityHeadersConfig:
    var cfg = SecurityHeadersConfig()
    cfg.content_security_policy = csp
    return cfg^


def test_sec_headers_stamps_when_not_last() raises:
    """安全头中间件**后面还挂着别的中间件**时也必须盖章.

    pipeline 是游标不是调用栈(见 ``Pipeline.cfg``):实现若在 ``next()`` 之后才读
    ``cfg()``,拿到的会是**后一个**中间件的配置 —— 而它的 CSP 默认空,于是整组
    安全头静默消失。只挂 SecurityHeaders 一个中间件时游标恰好仍指向自己,这种写法
    会假绿,所以这里故意在它后面再挂一个。
    """
    var app = Nova()

    var sh = SecurityHeadersMiddleware(_csp_config("default-src 'none'"))
    app.add_middleware(sh.install())

    var rid = RequestIDMiddleware()
    app.add_middleware(rid.install())

    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    var resp = client.get("/hi")
    assert_true(resp.status == 200, "sec headers → 200")
    assert_eq_str(
        String(resp.headers.get("Content-Security-Policy")),
        "default-src 'none'",
        "csp stamped when another middleware follows",
    )
    assert_eq_str(
        String(resp.headers.get("X-Content-Type-Options")),
        "nosniff",
        "xcto stamped when another middleware follows",
    )
    print("[PASS] sec_headers_stamps_when_not_last")


def test_sec_headers_default_csp_is_opt_in() raises:
    """默认不写 CSP(严格 CSP 是 opt-in),但其余基线头照旧."""
    var app = Nova()

    var sh = SecurityHeadersMiddleware()
    app.add_middleware(sh.install())

    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    var resp = client.get("/hi")
    assert_eq_str(
        String(resp.headers.get("Content-Security-Policy")),
        "",
        "default csp off (opt-in)",
    )
    assert_eq_str(
        String(resp.headers.get("X-Frame-Options")), "DENY", "default xfo"
    )
    print("[PASS] sec_headers_default_csp_is_opt_in")


def test_composition_with_crash() raises:
    var app = Nova()

    var recovery = RecoveryMiddleware(False, False)
    app.add_middleware(recovery.install())

    var logger = LoggerMiddleware("[nova]", LOG_LEVEL_INFO)
    app.add_middleware(logger.install())

    app.get("/crash", _crash)
    var client = TestClient.from_app(app)

    var resp = client.get("/crash")
    assert_true(resp.status == 500, "composition crash → 500")
    print("[PASS] composition_with_crash")


# ── Main ─────────────────────────────────────────────────────────────────

# ── Test: LegacyErrorBodiesMiddleware ────────────────────────────────────

def test_legacy_rewrites_problem_document() raises:
    var app = Nova()
    var lm = LegacyErrorBodiesMiddleware()
    app.add_middleware(lm.install())
    app.get("/conflict", _problem_resp)
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    var resp = client.get("/conflict")
    assert_true(resp.status == 409, "status preserved")
    var ct = String(resp.headers.get("Content-Type"))
    assert_true(
        ct.find("application/json") == 0,
        "problem+json must become plain json, got: " + ct,
    )
    var body = _body_str(resp)
    assert_true(
        body.find('{"status":409,"detail":"conflicting state"}') == 0,
        "legacy shape: " + body,
    )

    # a 2xx must pass through untouched
    var ok = client.get("/hi")
    assert_true(
        _body_str(ok) == "ok" and ok.status == 200,
        "2xx passthrough",
    )
    print("[PASS] legacy_rewrites_problem_document")


def test_legacy_keeps_validation_array() raises:
    var app = Nova()
    var lm = LegacyErrorBodiesMiddleware()
    app.add_middleware(lm.install())
    app.get("/validate", _problem_validation_resp)
    var client = TestClient.from_app(app)
    var resp = client.get("/validate")
    var body = _body_str(resp)
    # Validation came back as {"detail": [...]} in 1.x — the array must
    # stay an array, not gain a second layer of escaping.
    assert_true(
        body.find('{"detail":["name: required","age: must be positive"]}') == 0,
        "errors array carried as JSON: " + body,
    )
    print("[PASS] legacy_keeps_validation_array")

def test_legacy_leaves_foreign_bodies_and_fits_content_length() raises:
    """A body Nova did not write is not ours to rewrite, and a rewritten
    body ships with a Content-Length that matches it exactly."""
    var app = Nova()
    var lm = LegacyErrorBodiesMiddleware()
    app.add_middleware(lm.install())
    app.get("/plain", _plain_404)
    app.get("/long", _problem_resp)
    var client = TestClient.from_app(app)

    var plain = client.get("/plain")
    assert_true(plain.status == 404, "the status passes through")
    assert_true(
        _body_str(plain) == "nope"
        and String(plain.headers.get("Content-Type")).find("text/plain") == 0,
        "a non-problem error body is untouched",
    )

    var rewritten = client.get("/long")
    var body = _body_str(rewritten)
    assert_true(
        body.find('{\"status\":409,\"detail\":\"conflicting state\"}') == 0,
        "the rewrite still lands: " + body,
    )
    assert_true(
        String(rewritten.headers.get("Content-Length"))
        == String(body.byte_length()),
        "content-length matches the rewritten body, got "
        + String(rewritten.headers.get("Content-Length"))
        + " vs " + String(body.byte_length()),
    )


def _plain_404(req: NovaRequest) raises -> Response:
    var resp = Response(status=404, body=_doc_bytes("nope"))
    resp.headers.set("Content-Type", "text/plain; charset=utf-8")
    return resp^


def test_recovery_detail_gate_is_exact() raises:
    """The include_detail flag is a gate on the message itself: off means the
    exception text never leaves the process, on means it really lands
    in the document — and the body is problem+json like every other
    default error."""
    var quiet = RecoveryMiddleware(False, False)
    var app_q = Nova()
    app_q.add_middleware(quiet.install())
    app_q.get("/crash", _crash)
    var cq = TestClient.from_app(app_q)
    var rq = cq.get("/crash")
    var body_q = _body_str(rq)
    assert_true(body_q.find("simulated crash") < 0, "the message never leaves: " + body_q)
    assert_true(
        String(rq.headers.get("Content-Type")).find("application/problem+json") == 0,
        "the default error is a problem document: "
        + String(rq.headers.get("Content-Type")),
    )

    var loud = RecoveryMiddleware(True, False)
    var app_l = Nova()
    app_l.add_middleware(loud.install())
    app_l.get("/crash", _crash)
    var cl = TestClient.from_app(app_l)
    var rl = cl.get("/crash")
    assert_true(
        _body_str(rl).find("simulated crash") >= 0,
        "the message really lands: " + _body_str(rl),
    )


def main() raises:
    print("=== Nova Middleware Tests ===\n")

    # CorsConfig
    test_cors_config_default()
    test_cors_config_permissive()

    # CORSMiddleware
    test_cors_preflight_permissive()
    test_cors_normal_request_permissive()
    test_cors_custom_origin_allowed()
    test_cors_custom_origin_denied()
    test_cors_preflight_denied_origin()

    # SecurityHeadersMiddleware
    test_sec_headers_stamps_when_not_last()
    test_sec_headers_default_csp_is_opt_in()

    # LoggerMiddleware
    test_logger_basic()
    test_logger_custom_prefix()
    test_logger_development()

    # RecoveryMiddleware
    test_recovery_catches()
    test_recovery_ok_passthrough()
    test_recovery_include_detail()
    test_recovery_ctrl_detail_escapes()
    test_recovery_detail_gate_is_exact()

    # RateLimitMiddleware
    test_ratelimit_allows()
    test_ratelimit_tight_burst()
    test_ratelimit_rate_sets_the_refill_speed()
    test_ratelimit_default_429_is_a_problem_document()
    test_ratelimit_custom_message_stays_plain_json()
    test_ratelimit_default_is_one_bucket_for_everyone()
    test_ratelimit_per_client_table_outgrows_the_old_64()
    test_ratelimit_per_client_buckets()

    # RequestIDMiddleware
    test_requestid_echo()
    test_requestid_passthrough()
    test_requestid_custom_header()
    test_requestid_prefix_generation_and_state()

    # LegacyErrorBodiesMiddleware
    test_legacy_rewrites_problem_document()
    test_legacy_keeps_validation_array()
    test_legacy_leaves_foreign_bodies_and_fits_content_length()

    # Composition
    test_composition_basic()
    test_composition_with_crash()

    print("\n=== ALL MIDDLEWARE TESTS PASSED (" + String(23) + " tests) ===")
