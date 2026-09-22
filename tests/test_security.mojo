"""Tests for ``nova.security`` — CsrfMiddleware and SecurityHeaders."""

from std.collections import List
from std.python import Python, PythonObject

from nova.middlewares.configs import DEFAULT_CSP
from nova.security.csrf import (
    CsrfMiddleware, CsrfConfig, csrf_set_cookie, _token_matches,
)
from nova.security.headers import (
    SecurityHeadersMiddleware, SecurityHeadersConfig,
)


# ── Test helpers ────────────────────────────────────────────────────────


def assert_true(cond: Bool, msg: String) raises:
    if not cond:
        var err = "FAIL: " + msg
        raise Error(err)


def assert_false(cond: Bool, msg: String) raises:
    if cond:
        var err = "FAIL: " + msg
        raise Error(err)


def assert_eq(a: String, b: String, msg: String) raises:
    if a != b:
        var err = "FAIL: " + msg + " — expected '" + a + "' got '" + b + "'"
        raise Error(err)


# ── CsrfConfig ────────────────────────────────────────────────────────


def test_csrf_config_defaults() raises:
    """CsrfConfig has sensible defaults."""
    var cfg = CsrfConfig()
    assert_eq(cfg.cookie_name, "csrf_token", "cookie_name")
    assert_eq(cfg.header_name, "X-CSRF-Token", "header_name")
    assert_true(cfg.token_bytes == 32, "token_bytes default")


def test_csrf_config_custom() raises:
    """CsrfConfig can be customized."""
    var cfg = CsrfConfig()
    cfg.cookie_name = "xsrf"
    cfg.header_name = "X-XSRF-Token"
    cfg.token_bytes = 16
    assert_eq(cfg.cookie_name, "xsrf", "custom cookie_name")
    assert_eq(cfg.header_name, "X-XSRF-Token", "custom header_name")
    assert_true(cfg.token_bytes == 16, "custom token_bytes")


def test_csrf_compares_in_constant_time_by_default() raises:
    """The token compare is constant-time unless you ask for ``==``.

    Plain ``==`` finishes as soon as it meets the first differing byte,
    so someone able to time the response can recover the token a byte
    at a time. Since 2.0 the flag is on; the two compare paths agree
    on every input, so turning it off is about the timing only.
    """
    assert_true(
        CsrfConfig().constant_time == True,
        "constant_time is the default since 2.0",
    )
    var off = CsrfConfig()
    off.constant_time = False
    assert_false(off.constant_time, "and it can be turned back off")

    # The constant-time path is what now runs: same answers, no early exit.
    assert_true(
        _token_matches("abc123", "abc123", True), "equal tokens match"
    )
    assert_false(
        _token_matches("abc123", "abc124", True),
        "a token differing in the last byte is rejected — the compare does "
        "not stop at the first difference",
    )
    assert_false(
        _token_matches("abc123", "abc1234", True),
        "a longer token is rejected — the length gate still holds",
    )
    assert_true(
        _token_matches("abc123", "abc123", False),
        "control: with the flag off this is plain `==` — the flag did not "
        "become unconditional",
    )


def test_csrf_safe_methods() raises:
    """Default safe methods include GET, HEAD, OPTIONS, TRACE."""
    var cfg = CsrfConfig()
    var n = len(cfg.safe_methods)
    assert_true(n == 4, "should have 4 safe methods")
    assert_eq(cfg.safe_methods[0], "GET", "first safe method")
    assert_eq(cfg.safe_methods[1], "HEAD", "second safe method")
    assert_eq(cfg.safe_methods[2], "OPTIONS", "third safe method")
    assert_eq(cfg.safe_methods[3], "TRACE", "fourth safe method")


# ── CsrfMiddleware ─────────────────────────────────────────────────────


def test_csrf_middleware_create() raises:
    """CsrfMiddleware can be created."""
    var mw = CsrfMiddleware()
    _ = mw.install()


def test_csrf_middleware_with_config() raises:
    """CsrfMiddleware with custom config."""
    var cfg = CsrfConfig()
    cfg.cookie_name = "custom_csrf"
    var mw = CsrfMiddleware(cfg)
    _ = mw.install()


# ── SecurityHeadersConfig ──────────────────────────────────────────────


def test_sh_config_defaults() raises:
    """SecurityHeadersConfig has sensible defaults."""
    var cfg = SecurityHeadersConfig()
    assert_eq(cfg.x_frame_options, "DENY", "xfo default")
    assert_eq(cfg.x_content_type_options, "nosniff", "xcto default")
    assert_eq(cfg.referrer_policy, "strict-origin-when-cross-origin", "rp default")
    assert_true(cfg.hsts_max_age == 0, "hsts disabled by default")


def test_sh_config_permissive() raises:
    """Permissive config relaxes framing/COEP/COOP/CORP."""
    var cfg = SecurityHeadersConfig.permissive()
    assert_eq(cfg.x_frame_options, "SAMEORIGIN", "xfo permissive")
    assert_eq(cfg.cross_origin_embedder_policy, "unsafe-none", "coep permissive")
    assert_eq(cfg.cross_origin_opener_policy, "unsafe-none", "coop permissive")
    assert_eq(cfg.cross_origin_resource_policy, "cross-origin", "corp permissive")


def test_sh_config_production() raises:
    """Production config enables HSTS."""
    var cfg = SecurityHeadersConfig.production(hsts_max_age_sec=63072000)
    assert_true(cfg.hsts_max_age == 63072000, "hsts enabled")
    assert_eq(cfg.x_frame_options, "DENY", "xfo production")


def test_sh_production_ships_a_csp_by_default() raises:
    """``production()`` sends a CSP without being asked (since 2.0).

    An empty CSP blunts no XSS at all, and a preset called *production*
    that hardens HSTS while leaving it blank was the outlier. Both
    exits stay open: pass your own policy, or ``csp=""`` for none.
    """
    var p = SecurityHeadersConfig.production()
    assert_true(
        p.content_security_policy != "",
        "production() ships a CSP by default",
    )
    assert_eq(
        p.content_security_policy, DEFAULT_CSP, "and it is the documented one"
    )
    assert_true(
        p.content_security_policy.find("default-src") >= 0,
        "the default restricts sources (that is the point): "
        + p.content_security_policy,
    )

    var mine = SecurityHeadersConfig.production(csp="default-src 'none'")
    assert_eq(
        mine.content_security_policy,
        "default-src 'none'",
        "a passed policy replaces the default",
    )
    var off = SecurityHeadersConfig.production(csp="")
    assert_eq(
        off.content_security_policy, "", "csp=\"\" is the way back to none"
    )
    assert_true(
        SecurityHeadersConfig().content_security_policy == "",
        "control: the plain constructor is still CSP-free — only the "
        "production preset changed",
    )


# ── SecurityHeadersMiddleware ──────────────────────────────────────────


def test_sh_middleware_create() raises:
    """SecurityHeadersMiddleware can be created."""
    var mw = SecurityHeadersMiddleware()
    _ = mw.install()


def test_sh_middleware_permissive() raises:
    """SecurityHeadersMiddleware.permissive() works."""
    var mw = SecurityHeadersMiddleware.permissive()
    _ = mw.install()


def test_sh_middleware_production() raises:
    """SecurityHeadersMiddleware.production() works."""
    var mw = SecurityHeadersMiddleware.production()
    _ = mw.install()


# ── Test runner ─────────────────────────────────────────────────────────


def main() raises:
    var tests = List[String]()
    tests.append("test_csrf_config_defaults")
    tests.append("test_csrf_config_custom")
    tests.append("test_csrf_compares_in_constant_time_by_default")
    tests.append("test_csrf_safe_methods")
    tests.append("test_csrf_middleware_create")
    tests.append("test_csrf_middleware_with_config")
    tests.append("test_sh_config_defaults")
    tests.append("test_sh_config_permissive")
    tests.append("test_sh_config_production")
    tests.append("test_sh_production_ships_a_csp_by_default")
    tests.append("test_sh_middleware_create")
    tests.append("test_sh_middleware_permissive")
    tests.append("test_sh_middleware_production")

    var passed: Int = 0
    var failed: Int = 0
    var _out = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")

    for i in range(len(tests)):
        var name = tests[i]
        try:
            if name == "test_csrf_config_defaults":
                test_csrf_config_defaults()
            if name == "test_csrf_config_custom":
                test_csrf_config_custom()
            if name == "test_csrf_compares_in_constant_time_by_default":
                test_csrf_compares_in_constant_time_by_default()
            if name == "test_csrf_safe_methods":
                test_csrf_safe_methods()
            if name == "test_csrf_middleware_create":
                test_csrf_middleware_create()
            if name == "test_csrf_middleware_with_config":
                test_csrf_middleware_with_config()
            if name == "test_sh_config_defaults":
                test_sh_config_defaults()
            if name == "test_sh_config_permissive":
                test_sh_config_permissive()
            if name == "test_sh_config_production":
                test_sh_config_production()
            if name == "test_sh_production_ships_a_csp_by_default":
                test_sh_production_ships_a_csp_by_default()
            if name == "test_sh_middleware_create":
                test_sh_middleware_create()
            if name == "test_sh_middleware_permissive":
                test_sh_middleware_permissive()
            if name == "test_sh_middleware_production":
                test_sh_middleware_production()
            passed += 1
            _ = _out(PythonObject("  PASS: " + name + "\n"))
        except:
            failed += 1
            _ = _out(PythonObject("  FAIL: " + name + "\n"))

    var total = passed + failed
    var _py_str = Python.evaluate("lambda v: str(v)")
    _ = _out(PythonObject(
        "\nResults: " + String(_py_str(PythonObject(passed))) + "/"
        + String(_py_str(PythonObject(total))) + " passed\n"
    ))

    # Counted failures are worthless unless they reach the runner: every
    # segment is judged by this process's exit status (run_tests.sh sets
    # -o pipefail), so reporting "22/23" while exiting 0 keeps a red suite
    # green. Raise instead of silently returning.
    if failed > 0:
        raise Error(String(failed) + "/" + String(total) + " tests failed")
