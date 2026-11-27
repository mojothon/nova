"""``security/csrf`` — token comparison, generation, and the cookie
that hands a token to the browser, previously compile-only.

``_token_matches`` is the timing-safety contract: the constant-time
path must agree with plain ``==`` on every input, and the length
check stays outside the loop (length is not a secret).
"""

from nova.app import Nova
from nova.http.responses import html
from nova.http import Response
from nova.core.request import NovaRequest
from nova.middlewares.configs import CsrfConfig
from nova.security.csrf import (
    _generate_token,
    _token_matches,
    csrf_set_cookie,
    CsrfMiddleware,
)
from nova.testing.check import check
from nova.testing.client import TestClient, body_text


def case_token_matches_agrees_in_both_modes() raises:
    """The two comparison modes must agree on every input — the flag
    changes timing, never answers."""
    var pairs = List[String]()
    pairs.append("abcd")
    pairs.append("abcd")
    pairs.append("xbcd")
    pairs.append("abcx")
    pairs.append("abc")
    pairs.append("")
    pairs.append("")

    # equal / first byte differs / last byte differs / shorter / empty-empty
    check(_token_matches("abcd", "abcd", True), "equal tokens match, constant time")
    check(_token_matches("abcd", "abcd", False), "equal tokens match, plain")
    check(not _token_matches("abcd", "xbcd", True), "a first-byte difference fails, constant time")
    check(not _token_matches("abcd", "xbcd", False), "a first-byte difference fails, plain")
    check(not _token_matches("abcd", "abcx", True), "a last-byte difference fails, constant time")
    check(not _token_matches("abcd", "abcx", False), "a last-byte difference fails, plain")
    check(not _token_matches("abcd", "abc", True), "a shorter candidate fails, constant time")
    check(not _token_matches("abcd", "abc", False), "a shorter candidate fails, plain")
    check(_token_matches("", "", True), "two empty tokens match, constant time")
    check(_token_matches("", "", False), "two empty tokens match, plain")


def case_generated_tokens_are_hex_and_fresh() raises:
    var t = _generate_token(16)
    check(t.byte_length() == 32, "16 bytes render as 32 hex chars, got " + String(t.byte_length()))
    var is_hex = True
    for i in range(t.byte_length()):
        var c = Int(t.unsafe_ptr()[unsafe_offset=i])
        if not ((c >= 48 and c <= 57) or (c >= 97 and c <= 102)):
            is_hex = False
    check(is_hex, "the token is lowercase hex")
    var t2 = _generate_token(16)
    check(t != t2, "two tokens differ")
    check(_generate_token(0) == "", "zero bytes render as the empty token")


def case_cookie_carries_a_fresh_token() raises:
    var config = CsrfConfig()
    config.token_bytes = 8

    var resp = html("<html></html>")
    var before = len(resp.headers.get_all("Set-Cookie"))
    var returned = csrf_set_cookie(resp^, config)
    check(len(returned.headers.get_all("Set-Cookie")) == before + 1, "one Set-Cookie added")

    var cookie = String(returned.headers.get_all("Set-Cookie")[before])
    check(cookie.find("csrf_token=") == 0, "the cookie starts with the configured name")
    check(cookie.find("Path=/") > 0, "the cookie is scoped to the site root")
    check(cookie.find("SameSite=Lax") > 0, "SameSite is Lax")
    check(cookie.find("HttpOnly=False") > 0, "the cookie is readable from JS (that is the point)")

    var eq = cookie.find("=")
    var semi = cookie.find(";")
    var token = String(cookie[byte=eq + 1:semi])
    check(token.byte_length() == 16, "8 configured bytes render as 16 hex chars, got " + String(token.byte_length()))

    var resp2 = html("<html></html>")
    var r2 = csrf_set_cookie(resp2^, config)
    var cookie2 = String(r2.headers.get_all("Set-Cookie")[0])
    var eq2 = cookie2.find("=")
    var semi2 = cookie2.find(";")
    var token2 = String(cookie2[byte=eq2 + 1:semi2])
    check(token != token2, "two cookies carry different tokens")

    var custom = CsrfConfig()
    custom.cookie_name = "my_csrf"
    var resp3 = html("<html></html>")
    var r3 = csrf_set_cookie(resp3^, custom)
    var cookie3 = String(r3.headers.get_all("Set-Cookie")[0])
    check(cookie3.find("my_csrf=") == 0, "a custom cookie name is honoured")


def _echo_submit(req: NovaRequest) raises -> Response:
    return html("<ok/>")


def case_reject_body_names_csrf() raises:
    """A POST without a token answers the named problem document."""
    var app = Nova()
    var csrf = CsrfMiddleware()
    app.add_middleware(csrf.install())
    app.post("/submit", _echo_submit)
    var client = TestClient.from_app(app)
    var resp = client.post("/submit")
    check(resp.status == 403, "a tokenless POST is refused")
    check(
        body_text(resp).find("CSRF token missing or invalid") >= 0,
        "the 403 body names CSRF: " + body_text(resp),
    )


def main() raises:
    case_reject_body_names_csrf()
    case_token_matches_agrees_in_both_modes()
    case_generated_tokens_are_hex_and_fresh()
    case_cookie_carries_a_fresh_token()
    print("all csrf cases passed")
