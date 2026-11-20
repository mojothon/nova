# ── Test: TestClient cookie jar — B2 DX 摩擦修复 ────────────────────
# TestClient must keep a browser-like session automatically: collect
# Set-Cookie, inject Cookie on the next request, drop cookies expired
# via Max-Age=0.  This removes the manual _extract_cookie_value +
# _cookie_headers plumbing from session tests.

from std.python import PythonObject

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import HeaderMap, Response
from nova.http.responses import text
from nova.session import (
    mount_session,
    session_get,
    session_set,
    session_destroy,
    session_rotate,
    session_id,
)
from nova.testing.client import TestClient, body_text
from nova.testing.check import check
from nova.testing.cookies import TestCookieJar


def _fresh_cookie(value: String) raises -> HeaderMap:
    var h = HeaderMap()
    h.set("Cookie", "sid=" + value)
    return h^


def _set_h(req: NovaRequest) raises -> Response:
    session_set(req, "user", PythonObject("42"))
    session_set(req, "admin", PythonObject(True))
    return text("set")


def _get_h(req: NovaRequest) raises -> Response:
    var sess = session_get(req)
    try:
        var u = String(sess["user"])
        return text(u)
    except:
        return text("none")


def _nuke_h(req: NovaRequest) raises -> Response:
    session_destroy(req)
    return text("nuked")


def _rotate_h(req: NovaRequest) raises -> Response:
    session_rotate(req)
    return text("rotated")


def _id_h(req: NovaRequest) raises -> Response:
    return text(session_id(req))


def _sess_app(secret: String) raises -> TestClient:
    var app = Nova()
    _ = mount_session(app, secret=secret)
    app.get("/set", _set_h)
    app.get("/get", _get_h)
    app.get("/nuke", _nuke_h)
    app.get("/rotate", _rotate_h)
    app.get("/id", _id_h)
    return TestClient.from_app(app)


def _one_cookie(header: String) raises -> HeaderMap:
    var h = HeaderMap()
    h.append("Set-Cookie", header)
    return h^


def test_absorb_contracts() raises:
    """``absorb_headers``/``_absorb_one`` had no direct witness.

    The e2e session flow only ever feeds one well-formed signed cookie;
    the jar's parser branches — malformed headers, attribute stripping,
    the three expiry shapes, whole-word MAX-AGE matching — never ran.
    A wrong expiry matcher would silently eat live cookies (or keep
    dead ones) for every TestClient session test to inherit.
    """
    var j = TestCookieJar()
    # malformed headers change nothing: empty, no '=', nameless '='
    j.absorb_headers(_one_cookie(""))
    j.absorb_headers(_one_cookie("novalue"))
    j.absorb_headers(_one_cookie("=orphan"))
    check(j.is_empty(), "malformed headers leave the jar empty")

    # attributes are stripped: the value ends at the first ';'
    j.absorb_headers(_one_cookie("sid=abc; Path=/; HttpOnly"))
    check(j.get("sid") == "abc", "attributes after the value are stripped")
    check(j.header_value().find("sid=abc") >= 0, "the jar renders a Cookie header")

    # Max-Age=0 drops an existing cookie entirely
    j.absorb_headers(_one_cookie("sid=abc; Max-Age=0"))
    check(j.is_empty(), "Max-Age=0 drops the cookie")

    # ...also with spaces around the zero
    j.absorb_headers(_one_cookie("sid=abc"))
    j.absorb_headers(_one_cookie("sid=abc; Max-Age = 0"))
    check(j.is_empty(), "Max-Age = 0 with spaces also drops")

    # ...and via the epoch Expires
    j.absorb_headers(_one_cookie("sid=abc"))
    j.absorb_headers(_one_cookie("sid=abc; Expires=Thu, 01 Jan 1970 00:00:00 GMT"))
    check(j.is_empty(), "the epoch Expires also drops")

    # whole-word matching: a VALUE containing MAX-AGE=0 is data, not
    # an expiry directive — the cookie must survive
    j.absorb_headers(_one_cookie("a=MAX-AGE=0"))
    check(j.get("a") == "MAX-AGE=0", "a value with the substring survives")
    check(j.len() == 1, "and nothing was dropped")

    # two Set-Cookie entries on one header map are both absorbed
    var two = HeaderMap()
    two.append("Set-Cookie", "x=1")
    two.append("Set-Cookie", "y=2")
    j.absorb_headers(two)
    check(j.get("x") == "1" and j.get("y") == "2", "both entries land")
    check(j.len() == 3, "the jar now holds three cookies")
    print("[OK] test_absorb_contracts")


def main() raises:
    test_absorb_contracts()

    var client = _sess_app("test-secret-0123456789abcdef0123456789abcdef")

    # 1. no session on read-only request, jar stays empty
    var r0 = client.get("/get")
    check(body_text(r0) == "none", "no session → 'none'")
    check(client.cookie("sid") == "", "read-only → jar empty")
    print("[PASS] 1. lazy session leaves jar empty")

    # 2. create → cookie auto-collected, next request auto-injected
    var r1 = client.get("/set")
    check(r1.status == 200, "set status 200")
    check(r1.headers.get("Set-Cookie") != "", "set → Set-Cookie present")
    check(client.cookie("sid") != "", "jar collected sid")
    var r2 = client.get("/get")
    check(body_text(r2) == "42", "session persists via auto cookie (no manual headers)")
    var r2b = client.get("/get")
    check(body_text(r2b) == "42", "idempotent auto-cookie read")
    print("[PASS] 2. auto cookie injection persists session")

    # 3. explicit Cookie header still wins over the jar
    var r3 = client.get("/get", headers=_fresh_cookie("other-value"))
    check(body_text(r3) == "none", "explicit stale cookie → no session")
    var r3b = client.get("/get")
    check(body_text(r3b) == "42", "jar cookie restored after explicit override")
    print("[PASS] 3. explicit Cookie header takes precedence")

    # 4. destroy → response expires cookie, jar entry dropped
    var r4 = client.get("/nuke")
    var sc4 = r4.headers.get("Set-Cookie")
    check(sc4 != "" and sc4.find("Max-Age=0") >= 0, "nuke → expiring Set-Cookie")
    check(client.cookie("sid") == "", "jar dropped after Max-Age=0")
    var r4b = client.get("/get")
    check(body_text(r4b) == "none", "destroyed session gone via jar")
    print("[PASS] 4. destroy clears jar and session")

    # 5. rotate → jar tracks the new signed value automatically
    var r5 = client.get("/set")
    var cv5 = client.cookie("sid")
    check(cv5 != "", "jar has sid after set")
    var old5 = cv5[byte=0:cv5.find(".")]
    var r5b = client.get("/rotate")
    check(client.cookie("sid") != cv5, "rotate → jar has new cookie value")
    var new5 = client.cookie("sid")[byte=0:client.cookie("sid").find(".")]
    check(new5 != old5, "rotate → new session id in jar")
    var r5c = client.get("/get")
    check(body_text(r5c) == "42", "rotated session readable via jar")
    print("[PASS] 5. rotate updates jar automatically")

    # 6. clear_cookies() resets client to anonymous
    client.clear_cookies()
    var r6 = client.get("/get")
    check(body_text(r6) == "none", "clear_cookies → anonymous")
    print("[PASS] 6. clear_cookies resets to anonymous")

    # 7. set_cookie() seeds a jar before a request (manual provisioning)
    client.clear_cookies()
    var r7 = client.get("/set")
    var cv7 = client.cookie("sid")
    client.clear_cookies()
    client.set_cookie("sid", cv7)
    var r7b = client.get("/get")
    check(body_text(r7b) == "42", "set_cookie seed → session restored")
    print("[PASS] 7. set_cookie seeds jar before first request")

    print("[PASS] B2 TestClient cookie jar")
