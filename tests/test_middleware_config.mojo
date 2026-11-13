"""Middleware configuration identity — each instance reads its own config.

Middleware cannot capture their configuration in a closure, so it travels
beside the handler instead. The failure mode of any such scheme is *two
instances agreeing on one slot*: the second install silently decides the
behaviour of the first, and no single-app test can see it — an app with one
CORS instance installed behaves exactly as specified either way. That is the
bug this file exists to prevent, so nearly every case builds **two apps in one
process** and asserts each still reads its own configuration.

Request-path note: these assert what is observable through ``TestClient``,
not how the configuration is stored, so the storage can change again without
these tests having to be rewritten.
"""

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import HeaderMap, Response
from nova.http.responses import text
from std.collections import List
from nova.testing.check import check
from nova.testing.client import TestClient
from nova.middlewares.cors import CORSMiddleware, CorsConfig
from nova.middlewares.requestid import RequestIDMiddleware
from nova.cache.types import CacheConfig, CacheMiddleware
from nova.security.csrf import CsrfConfig, CsrfMiddleware
from nova.security.headers import SecurityHeadersConfig, SecurityHeadersMiddleware


# ── Helpers ─────────────────────────────────────────────────────────────────


def _ok(req: NovaRequest) raises -> Response:
    return text("ok", 200)


def _cors_app(var cfg: CorsConfig) raises -> Nova:
    var app = Nova()
    app.disable_openapi_docs()
    var cors = CORSMiddleware(cfg^)
    app.add_middleware(cors.install())
    app.get("/hi", _ok)
    return app^


def _hdr(origin: String) raises -> HeaderMap:
    var h = HeaderMap()
    h.set("Origin", origin)
    return h^


def _preflight_hdr(origin: String, acrh: String = "") raises -> HeaderMap:
    var h = _hdr(origin)
    h.set("Access-Control-Request-Method", "POST")
    if acrh != "":
        h.set("Access-Control-Request-Headers", acrh)
    return h^


# ── Tests: two instances keep their own config ──────────────────────────────


def test_two_apps_keep_distinct_origins() raises:
    var cfg_a = CorsConfig()
    cfg_a.allowed_origins.append("https://a.example")
    var cfg_b = CorsConfig()
    cfg_b.allowed_origins.append("https://b.example")

    var app_1 = _cors_app(cfg_a^)
    var client_a = TestClient.from_app(app_1)
    var app_2 = _cors_app(cfg_b^)
    var client_b = TestClient.from_app(app_2)

    var ra = client_a.get("/hi", headers=_hdr("https://a.example"))
    var rb = client_b.get("/hi", headers=_hdr("https://b.example"))
    check(
        String(ra.headers.get("Access-Control-Allow-Origin")) == "https://a.example",
        "app A echoes the origin it allows",
    )
    check(
        String(rb.headers.get("Access-Control-Allow-Origin")) == "https://b.example",
        "app B echoes the origin it allows",
    )
    print("[PASS] two_apps_keep_distinct_origins")


def test_instance_does_not_accept_the_other_origin() raises:
    var cfg_a = CorsConfig()
    cfg_a.allowed_origins.append("https://a.example")
    var app_3 = _cors_app(cfg_a^)
    var client_a = TestClient.from_app(app_3)

    # Denied origins pass through to the handler untouched — no CORS headers,
    # which is how the browser learns "not allowed".
    var r = client_a.get("/hi", headers=_hdr("https://b.example"))
    check(r.status == 200, "denied cross-origin still reaches the handler")
    check(
        String(r.headers.get("Access-Control-Allow-Origin")) == "",
        "no Allow-Origin for an origin this instance never listed",
    )
    print("[PASS] instance_does_not_accept_the_other_origin")


def test_exposed_headers_do_not_leak_between_instances() raises:
    var plain = CorsConfig()
    plain.allowed_origins.append("https://a.example")
    var exposed = CorsConfig()
    exposed.allowed_origins.append("https://a.example")
    exposed.exposed_headers.append("X-Total-Count")

    var app_4 = _cors_app(plain^)
    var c_plain = TestClient.from_app(app_4)
    var app_5 = _cors_app(exposed^)
    var c_exposed = TestClient.from_app(app_5)

    var rp = c_plain.get("/hi", headers=_hdr("https://a.example"))
    var re = c_exposed.get("/hi", headers=_hdr("https://a.example"))
    check(
        String(rp.headers.get("Access-Control-Expose-Headers")) == "",
        "instance without exposed_headers emits none",
    )
    check(
        String(re.headers.get("Access-Control-Expose-Headers")) == "X-Total-Count",
        "instance with exposed_headers emits its own",
    )
    print("[PASS] exposed_headers_do_not_leak_between_instances")


# ── Tests: preflight values ─────────────────────────────────────────────────


def test_preflight_method_list_is_joined_with_comma_space() raises:
    """The list used to be joined by a Python ``join``; it is built in Mojo
    now. Same string either way, or browsers get a method list they cannot
    parse."""
    var app_6 = _cors_app(CorsConfig.permissive())
    var client = TestClient.from_app(app_6)
    var r = client.options(
        "/hi", headers=_preflight_hdr("https://a.example")
    )
    check(r.status == 204, "preflight → 204")
    check(
        String(r.headers.get("Access-Control-Allow-Methods"))
        == "GET, HEAD, POST, PUT, DELETE, PATCH, OPTIONS",
        "Allow-Methods joined with ', '",
    )
    print("[PASS] preflight_method_list_is_joined_with_comma_space")


def test_preflight_pinned_headers_win_over_echo() raises:
    var cfg = CorsConfig.permissive()
    cfg.allowed_headers.append("X-Pinned")
    var app_7 = _cors_app(cfg^)
    var client = TestClient.from_app(app_7)
    var r = client.options(
        "/hi", headers=_preflight_hdr("https://a.example", "X-Asked")
    )
    check(
        String(r.headers.get("Access-Control-Allow-Headers"))
        == "Content-Type, Authorization, X-Pinned",
        "configured list is echoed, not the requested one",
    )
    print("[PASS] preflight_pinned_headers_win_over_echo")


def test_preflight_echoes_requested_headers_when_unset() raises:
    var cfg = CorsConfig.permissive()
    cfg.allowed_headers = List[String]()
    var app_8 = _cors_app(cfg^)
    var client = TestClient.from_app(app_8)
    var r = client.options(
        "/hi", headers=_preflight_hdr("https://a.example", "X-Asked")
    )
    check(
        String(r.headers.get("Access-Control-Allow-Headers")) == "X-Asked",
        "requested headers echoed when no list is pinned",
    )
    print("[PASS] preflight_echoes_requested_headers_when_unset")


def test_preflight_max_age_comes_from_instance() raises:
    var cfg = CorsConfig.permissive()
    cfg.max_age = 120
    var app_9 = _cors_app(cfg^)
    var client = TestClient.from_app(app_9)
    var r = client.options(
        "/hi", headers=_preflight_hdr("https://a.example")
    )
    check(
        String(r.headers.get("Access-Control-Max-Age")) == "120",
        "Max-Age reflects this instance's config",
    )
    print("[PASS] preflight_max_age_comes_from_instance")


# ── Tests: credentials never get a wildcard ─────────────────────────────────


def test_credentialed_instance_never_answers_wildcard() raises:
    var wild = CorsConfig.permissive()
    var creds = CorsConfig()
    creds.allowed_origins.append("https://a.example")
    creds.allow_credentials = True

    var app_10 = _cors_app(wild^)
    var c_wild = TestClient.from_app(app_10)
    var app_11 = _cors_app(creds^)
    var c_creds = TestClient.from_app(app_11)

    var rw = c_wild.get("/hi", headers=_hdr("https://a.example"))
    check(
        String(rw.headers.get("Access-Control-Allow-Origin")) == "*",
        "non-credentialed instance may answer '*'",
    )
    var rc = c_creds.get("/hi", headers=_hdr("https://a.example"))
    check(
        String(rc.headers.get("Access-Control-Allow-Origin")) == "https://a.example",
        "credentialed instance echoes the exact origin",
    )
    check(
        String(rc.headers.get("Access-Control-Allow-Credentials")) == "true",
        "credentialed instance sends Allow-Credentials",
    )
    print("[PASS] credentialed_instance_never_answers_wildcard")


def test_wildcard_with_credentials_refuses_rather_than_echoing_star() raises:
    """``*`` and credentialed cannot coexist (Fetch §3.2.1). Nova resolves the
    contradiction by refusing the request rather than answering ``*``, which
    would authorise every origin with cookies attached. Deliberate, and worth
    pinning: "make it friendlier" here is a security regression."""
    var cfg = CorsConfig.permissive()
    cfg.allow_credentials = True
    var app_10 = _cors_app(cfg^)
    var client = TestClient.from_app(app_10)

    var r = client.get("/hi", headers=_hdr("https://a.example"))
    check(r.status == 200, "request still reaches the handler")
    check(
        String(r.headers.get("Access-Control-Allow-Origin")) == "",
        "no Allow-Origin when wildcard and credentials are combined",
    )
    print("[PASS] wildcard_with_credentials_refuses_rather_than_echoing_star")


# ── Tests: request id ───────────────────────────────────────────────────────


def test_request_id_header_name_and_prefix_are_per_instance() raises:
    var app = Nova()
    app.disable_openapi_docs()
    var rid = RequestIDMiddleware(
        header_name="X-Correlation-Id", generate_id=True, prefix="trace-"
    )
    app.add_middleware(rid.install())
    app.get("/hi", _ok)
    var app_12 = app^
    var client = TestClient.from_app(app_12)

    var r = client.get("/hi", headers=HeaderMap())
    var got = String(r.headers.get("X-Correlation-Id"))
    check(got != "", "custom header name is echoed")
    check(_starts_with(got, "trace-"), "generated id carries the configured prefix")
    check(
        String(r.headers.get("X-Request-ID")) == "",
        "the default header name is not written alongside",
    )
    print("[PASS] request_id_header_name_and_prefix_are_per_instance")


# ── Tests: instances that used to share one constant config key ──────────────


def test_security_headers_instances_do_not_overwrite_each_other() raises:
    """``SecurityHeadersMiddleware`` used to store under the constant key
    ``"sec_headers"``, so the second install anywhere in the process decided
    the headers of the first. Two apps, two header sets."""
    var strict = SecurityHeadersConfig.production(600)
    var relaxed = SecurityHeadersConfig.permissive()

    var app_strict = Nova()
    app_strict.disable_openapi_docs()
    var mw_strict = SecurityHeadersMiddleware(strict)
    app_strict.add_middleware(mw_strict.install())
    app_strict.get("/hi", _ok)

    var app_relaxed = Nova()
    app_relaxed.disable_openapi_docs()
    var mw_relaxed = SecurityHeadersMiddleware(relaxed)
    app_relaxed.add_middleware(mw_relaxed.install())
    app_relaxed.get("/hi", _ok)

    var c_strict = TestClient.from_app(app_strict)
    var c_relaxed = TestClient.from_app(app_relaxed)

    var rs = c_strict.get("/hi", headers=HeaderMap())
    var rr = c_relaxed.get("/hi", headers=HeaderMap())
    check(
        String(rs.headers.get("Strict-Transport-Security"))
        == "max-age=600; includeSubDomains",
        "instance A gets its own HSTS max-age",
    )
    check(
        String(rr.headers.get("Strict-Transport-Security")) == "",
        "instance B is not stamped with instance A's HSTS",
    )
    check(
        String(rs.headers.get("X-Frame-Options")) == "DENY",
        "instance A keeps the default framing",
    )
    check(
        String(rr.headers.get("X-Frame-Options")) == "SAMEORIGIN",
        "instance B keeps the permissive framing",
    )
    print("[PASS] security_headers_instances_do_not_overwrite_each_other")


def test_csrf_instances_keep_their_own_exempt_paths() raises:
    """Same bug, CSRF flavour: constant key ``"csrf"``. One instance exempts
    ``/hooks/webhook``; the other exempts nothing. Only the first should let
    an untokened POST through."""
    var exempting = CsrfConfig()
    exempting.exempt_paths.append("/hooks/webhook")
    var plain = CsrfConfig()

    var app_ex = Nova()
    app_ex.disable_openapi_docs()
    var mw_ex = CsrfMiddleware(exempting)
    app_ex.add_middleware(mw_ex.install())
    app_ex.post("/hooks/webhook", _ok)

    var app_plain = Nova()
    app_plain.disable_openapi_docs()
    var mw_plain = CsrfMiddleware(plain)
    app_plain.add_middleware(mw_plain.install())
    app_plain.post("/hooks/webhook", _ok)

    var c_ex = TestClient.from_app(app_ex)
    var c_plain = TestClient.from_app(app_plain)

    var form_ex = HeaderMap()
    form_ex.set("Content-Type", "application/x-www-form-urlencoded")
    var r_ex = c_ex.post("/hooks/webhook", body=_form_body(), headers=form_ex^)
    check(r_ex.status == 200, "exempt instance lets the POST through")

    var form_plain = HeaderMap()
    form_plain.set("Content-Type", "application/x-www-form-urlencoded")
    var r_plain = c_plain.post(
        "/hooks/webhook", body=_form_body(), headers=form_plain^
    )
    check(r_plain.status == 403, "non-exempt instance refuses it")
    print("[PASS] csrf_instances_keep_their_own_exempt_paths")


def _form_body() raises -> List[UInt8]:
    """``a=1`` as bytes — TestClient takes bodies as ``List[UInt8]``."""
    var raw = "a=1"
    var out = List[UInt8]()
    var src = raw.unsafe_ptr()
    for i in range(raw.byte_length()):
        out.append(src.unsafe_offset(i)[])
    return out^


def _starts_with(s: String, prefix: String) -> Bool:
    if prefix.byte_length() > s.byte_length():
        return False
    var sp = s.unsafe_ptr()
    var pp = prefix.unsafe_ptr()
    for i in range(prefix.byte_length()):
        if sp.unsafe_offset(i)[] != pp.unsafe_offset(i)[]:
            return False
    return True



# ── Tests: cache instances keep their own TTL ────────────────────────────────


def test_cache_instances_keep_their_own_ttl() raises:
    """``CacheMiddleware`` used to install under the constant key ``"cache"``,
    so whichever instance installed last in the process decided the TTL of
    every mount — including ones that chose something deliberately shorter.
    Two apps, two advertised max-age values."""
    var fast = CacheConfig.permissive(ttl_sec=15.0)
    var slow = CacheConfig.permissive(ttl_sec=90.0)

    var app_fast = Nova()
    app_fast.disable_openapi_docs()
    var mw_fast = CacheMiddleware(fast)
    app_fast.add_middleware(mw_fast.install())
    app_fast.get("/hi", _ok)

    var app_slow = Nova()
    app_slow.disable_openapi_docs()
    var mw_slow = CacheMiddleware(slow)
    app_slow.add_middleware(mw_slow.install())
    app_slow.get("/hi", _ok)

    var c_fast = TestClient.from_app(app_fast)
    var c_slow = TestClient.from_app(app_slow)

    var r_fast = c_fast.get("/hi", headers=HeaderMap())
    check(
        String(r_fast.headers.get("Cache-Control")) == "public, max-age=15",
        "short-lived instance advertises its own 15s",
    )
    var r_slow = c_slow.get("/hi", headers=HeaderMap())
    check(
        String(r_slow.headers.get("Cache-Control")) == "public, max-age=90",
        "long-lived instance advertises its own 90s",
    )
    print("[PASS] cache_instances_keep_their_own_ttl")


def test_security_headers_stamp_every_field_and_skip_empty_ones() raises:
    """Every configured header is stamped with its exact value, and an
    empty/zero field means "send nothing" — not "send an empty header"."""
    var app_all = Nova()
    app_all.disable_openapi_docs()
    var mw_all = SecurityHeadersMiddleware(SecurityHeadersConfig())
    app_all.add_middleware(mw_all.install())
    app_all.get("/hi", _ok)
    var ca = TestClient.from_app(app_all)
    var ra = ca.get("/hi", headers=HeaderMap())
    check(
        String(ra.headers.get("Content-Security-Policy")) == "",
        "a CSP is opt-in — the default config sends none",
    )
    check(
        String(ra.headers.get("X-Content-Type-Options")) == "nosniff",
        "nosniff is stamped by default",
    )
    check(
        String(ra.headers.get("Referrer-Policy"))
        == "strict-origin-when-cross-origin",
        "the referrer policy is stamped",
    )
    check(
        String(ra.headers.get("Permissions-Policy"))
        == "accelerometer=(), camera=(), geolocation=(), microphone=(), payment=()",
        "the permissions policy is stamped verbatim",
    )
    check(
        String(ra.headers.get("Cross-Origin-Embedder-Policy")) == "require-corp",
        "COEP is stamped",
    )
    check(
        String(ra.headers.get("Cross-Origin-Opener-Policy")) == "same-origin",
        "COOP is stamped",
    )
    check(
        String(ra.headers.get("Cross-Origin-Resource-Policy")) == "same-origin",
        "CORP is stamped",
    )

    var quiet = SecurityHeadersConfig()
    quiet.content_security_policy = ""
    quiet.x_content_type_options = ""
    quiet.permissions_policy = ""
    quiet.hsts_max_age = 0
    quiet.cross_origin_opener_policy = ""
    var app_quiet = Nova()
    app_quiet.disable_openapi_docs()
    var mw_quiet = SecurityHeadersMiddleware(quiet)
    app_quiet.add_middleware(mw_quiet.install())
    app_quiet.get("/hi", _ok)
    var cq = TestClient.from_app(app_quiet)
    var rq = cq.get("/hi", headers=HeaderMap())
    check(
        String(rq.headers.get("Content-Security-Policy")) == "",
        "an empty CSP sends no header",
    )
    check(
        String(rq.headers.get("X-Content-Type-Options")) == "",
        "an empty nosniff sends no header",
    )
    check(
        String(rq.headers.get("Permissions-Policy")) == "",
        "an empty permissions policy sends no header",
    )
    check(
        String(rq.headers.get("Strict-Transport-Security")) == "",
        "hsts 0 disables the header entirely",
    )
    check(
        String(rq.headers.get("Cross-Origin-Opener-Policy")) == "",
        "an empty COOP sends no header",
    )


def test_production_and_permissive_defaults_and_csrf_posture() raises:
    """The factory defaults are the security posture — assert them directly.

    The instance-isolation tests drive configs through middleware and a
    TestClient, so the *factory defaults themselves* were never looked
    at: ``production()`` ships a one-year HSTS **and** a CSP whose whole
    point is ``default-src 'self'`` (inline scripts and CDN resources
    stop working until allowed back) — a drift to an empty CSP blunts
    nothing and no header test pins it.  And ``CsrfConfig``'s defaults
    are the timing posture: the constant-time comparison is on by
    default (plain ``==`` leaks the token a byte at a time) with
    256-bit tokens.
    """
    var prod = SecurityHeadersConfig.production()
    check(
        prod.hsts_max_age == 31536000,
        "production HSTS is one year, got " + String(prod.hsts_max_age),
    )
    check(
        prod.content_security_policy.find("default-src 'self'") >= 0,
        "the shipped CSP locks sources to self",
    )
    check(
        prod.content_security_policy.find("object-src 'none'") >= 0,
        "plugins are closed",
    )
    check(
        prod.content_security_policy.find("frame-ancestors 'self'") >= 0,
        "framing is closed",
    )

    var no_csp = SecurityHeadersConfig.production(csp="")
    check(
        no_csp.content_security_policy == "",
        'csp="" ships no CSP at all (the 1.x exit stays open)',
    )
    check(
        no_csp.hsts_max_age == 31536000,
        "turning the CSP off does not turn HSTS off",
    )

    var perm = SecurityHeadersConfig.permissive()
    check(perm.hsts_max_age == 0, "permissive has no HSTS")
    check(perm.content_security_policy == "", "permissive ships no CSP")
    check(
        perm.cross_origin_embedder_policy == "unsafe-none",
        "permissive relaxes COEP",
    )
    check(
        perm.cross_origin_resource_policy == "cross-origin",
        "permissive relaxes CORP",
    )
    check(
        perm.x_frame_options == "SAMEORIGIN",
        "permissive keeps framing relaxed but not open",
    )

    var csrf = CsrfConfig()
    check(
        csrf.constant_time,
        "the timing-safe token comparison is on by default",
    )
    check(
        csrf.token_bytes == 32,
        "tokens are 256-bit, got " + String(csrf.token_bytes),
    )
    check(
        csrf.cookie_name == "csrf_token" and csrf.header_name == "X-CSRF-Token",
        "the default names match the docs",
    )
    check(
        len(csrf.safe_methods) == 4 and csrf.safe_methods[0] == "GET"
        and csrf.safe_methods[3] == "TRACE",
        "exactly GET/HEAD/OPTIONS/TRACE are safe",
    )


def main() raises:
    test_two_apps_keep_distinct_origins()
    test_instance_does_not_accept_the_other_origin()
    test_exposed_headers_do_not_leak_between_instances()
    test_preflight_method_list_is_joined_with_comma_space()
    test_preflight_pinned_headers_win_over_echo()
    test_preflight_echoes_requested_headers_when_unset()
    test_preflight_max_age_comes_from_instance()
    test_credentialed_instance_never_answers_wildcard()
    test_wildcard_with_credentials_refuses_rather_than_echoing_star()
    test_security_headers_instances_do_not_overwrite_each_other()
    test_security_headers_stamp_every_field_and_skip_empty_ones()
    test_csrf_instances_keep_their_own_exempt_paths()
    test_cache_instances_keep_their_own_ttl()
    test_request_id_header_name_and_prefix_are_per_instance()
    test_production_and_permissive_defaults_and_csrf_posture()
    print("\n=== ALL MIDDLEWARE CONFIG TESTS PASSED (14 tests) ===")
