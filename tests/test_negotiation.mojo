"""Tests for content negotiation (Accept header parsing).

Covers:
    - Empty / wildcard Accept → default JSON
    - JSON preference (with/without q)
    - HTML preference
    - Plain text preference
    - negotiate_response() builds correct Content-Type
    - Quality-value tie-breaking
"""

from std.python import Python, PythonObject
from std.collections import List

from nova.http.responses import negotiate, negotiate_response
from nova.testing.client import body_text


# ── Helpers ──────────────────────────────────────────────────────────


def _assert_eq(a: String, b: String, msg: String) raises:
    if a != b:
        raise Error("FAIL: " + msg + " — expected '" + b + "' got '" + a + "'")


def _assert_true(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


# ── negotiate() tests ─────────────────────────────────────────────────


def test_empty_accept_defaults_json() raises:
    """Empty Accept → application/json."""
    var fmt = negotiate("")
    _assert_eq(fmt, "application/json", "empty accept")
    print("[PASS] empty_accept_defaults_json")


def test_wildcard_accept_defaults_json() raises:
    """Accept: */* → application/json."""
    var fmt = negotiate("*/*")
    _assert_eq(fmt, "application/json", "wildcard accept")
    print("[PASS] wildcard_accept_defaults_json")


def test_json_preferred() raises:
    """Accept: application/json → application/json."""
    var fmt = negotiate("application/json")
    _assert_eq(fmt, "application/json", "json preferred")
    print("[PASS] json_preferred")


def test_html_preferred() raises:
    """Accept: text/html → text/html."""
    var fmt = negotiate("text/html")
    _assert_eq(fmt, "text/html", "html preferred")
    print("[PASS] html_preferred")


def test_plain_text_preferred() raises:
    """Accept: text/plain → text/plain."""
    var fmt = negotiate("text/plain")
    _assert_eq(fmt, "text/plain", "plain text preferred")
    print("[PASS] plain_text_preferred")


def test_json_with_q_value() raises:
    """Accept: text/html;q=0.9, application/json;q=1.0 → json (higher q)."""
    var fmt = negotiate("text/html;q=0.9, application/json;q=1.0")
    _assert_eq(fmt, "application/json", "json higher q wins")
    print("[PASS] json_with_q_value")


def test_html_higher_q() raises:
    """Accept: application/json;q=0.5, text/html;q=0.9 → html (higher q)."""
    var fmt = negotiate("application/json;q=0.5, text/html;q=0.9")
    _assert_eq(fmt, "text/html", "html higher q wins")
    print("[PASS] html_higher_q")


def test_multiple_types_json_first() raises:
    """JSON listed first without q still wins over text/*."""
    var fmt = negotiate("application/json, text/html")
    _assert_eq(fmt, "application/json", "json first no q")
    print("[PASS] multiple_types_json_first")



def test_html_with_spaces() raises:
    """Whitespace in Accept header is stripped."""
    var fmt = negotiate("  text/html ,  application/json  ")
    _assert_eq(fmt, "text/html", "html with spaces")
    print("[PASS] html_with_spaces")


# ── negotiate_response() tests ───────────────────────────────────────


def test_negotiate_response_json() raises:
    """Negotiate_response with JSON accept → JSON Content-Type."""
    var resp = negotiate_response(
        "application/json",
        json_data='{"msg":"hello"}',
        html_data="<h1>hello</h1>",
        text_data="hello",
    )
    var ct = String(resp.headers.get("Content-Type"))
    _assert_true(ct.startswith("application/json"), "Content-Type is json: " + ct)
    print("[PASS] negotiate_response_json")


def test_negotiate_response_html() raises:
    """Negotiate_response with HTML accept → HTML Content-Type."""
    var resp = negotiate_response(
        "text/html",
        json_data='{"msg":"hello"}',
        html_data="<h1>hello</h1>",
        text_data="hello",
    )
    var ct = String(resp.headers.get("Content-Type"))
    _assert_true(ct.startswith("text/html"), "Content-Type is html: " + ct)
    print("[PASS] negotiate_response_html")


def test_negotiate_response_text() raises:
    """Negotiate_response with text/plain accept → text/plain Content-Type."""
    var resp = negotiate_response(
        "text/plain",
        json_data='{"msg":"hello"}',
        html_data="<h1>hello</h1>",
        text_data="hello",
    )
    var ct = String(resp.headers.get("Content-Type"))
    _assert_true(ct.startswith("text/plain"), "Content-Type is text/plain: " + ct)
    print("[PASS] negotiate_response_text")


# ── Runner ───────────────────────────────────────────────────────────


def main() raises:
    test_empty_accept_defaults_json()
    test_wildcard_accept_defaults_json()
    test_json_preferred()
    test_html_preferred()
    test_plain_text_preferred()
    test_json_with_q_value()
    test_html_higher_q()
    test_multiple_types_json_first()
    test_html_with_spaces()
    test_negotiate_response_json()
    test_negotiate_response_html()
    test_negotiate_response_text()
    print("\n=== Content Negotiation: ALL TESTS PASSED ===")
