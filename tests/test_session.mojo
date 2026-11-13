"""Tests for Nova server-side sessions.

Covers signed-cookie create/verify/tamper-reject, the full request flow
(create, persist across requests, lazy creation, destroy, rotate), lazy
TTL expiry in the memory store, and the Redis-backed store (skipped when
no Redis is reachable).

NOTE: assertions use ``check()`` (nova.testing.check) instead of the
built-in ``assert`` — Mojo 1.0.0 (ed45d567) compiles ``assert`` into a
no-op, which would silently make every check here vacuous.
"""
from std.collections import Dict
from std.python import Python, PythonObject

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import HeaderMap, Response
from nova.http.responses import text
from nova.session import (
    mount_session,
    session_get,
    session_set,
    session_touch,
    session_destroy,
    session_rotate,
    session_id,
)
from nova.session.middleware import _cookie_value, _new_sid, _parse_cookie_value
from nova.session.store import RedisSessionStore, SessionMemory, _SWEEP_EVERY
from nova.tasks.redis_client import RedisClient
from nova.testing.client import TestClient, body_text
from nova.testing.check import check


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


def _touch_h(req: NovaRequest) raises -> Response:
    session_touch(req)
    return text("touched")


def _nuke_h(req: NovaRequest) raises -> Response:
    session_destroy(req)
    return text("nuked")


def _rotate_h(req: NovaRequest) raises -> Response:
    session_rotate(req)
    return text("rotated")


def _rotate_twice_h(req: NovaRequest) raises -> Response:
    session_rotate(req)
    var intermediate = session_id(req)
    session_rotate(req)
    return text(intermediate)


def _rotate_destroy_h(req: NovaRequest) raises -> Response:
    session_rotate(req)
    session_destroy(req)
    session_rotate(req)
    session_touch(req)
    return text(session_id(req))


def _id_h(req: NovaRequest) raises -> Response:
    return text(session_id(req))


def _sess_app(secret: String) raises -> TestClient:
    var app = Nova()
    var mw = mount_session(app, secret=secret)
    app.get("/set", _set_h)
    app.get("/get", _get_h)
    app.get("/touch", _touch_h)
    app.get("/nuke", _nuke_h)
    app.get("/rotate", _rotate_h)
    app.get("/rotate-twice", _rotate_twice_h)
    app.get("/rotate-destroy", _rotate_destroy_h)
    app.get("/id", _id_h)
    return TestClient.from_app(app)


def _extract_cookie_value(set_cookie_header: String) raises -> String:
    """Pull the raw value out of a ``Set-Cookie: sid=<value>; ...`` header."""
    var eq = set_cookie_header.find("=")
    if eq < 0:
        return ""
    var semi = set_cookie_header.find(";", eq + 1)
    if semi < 0:
        return String(set_cookie_header[byte=eq + 1:])
    return String(set_cookie_header[byte=eq + 1:semi])


def _cookie_headers(value: String) raises -> HeaderMap:
    var h = HeaderMap()
    h.set("Cookie", "sid=" + value)
    return h^


def _probe_redis() raises -> Bool:
    """Return True when a Redis server answers on the default endpoint."""
    try:
        var probe = RedisClient.connect("127.0.0.1", 6379)
        var ok = probe.ping()
        probe.close()
        return ok
    except:
        return False


def main() raises:
    print()
    print("=== Nova Server-Side Session Tests ===")
    print()

    var secret = "test-secret-0123456789abcdef0123456789abcdef"

    # 1. signed cookie roundtrip
    var sid = "aabbccdd00112233445566778899aabb"
    var cv = _cookie_value(sid, secret)
    var parsed = _parse_cookie_value(cv, secret)
    check(parsed == sid, "signed cookie roundtrip")
    print("[PASS] 1. signed cookie roundtrip")

    # 2. tampered cookie rejected
    var tampered = cv + "x"
    var p2 = _parse_cookie_value(tampered, secret)
    check(p2 == "", "tampered cookie rejected")
    print("[PASS] 2. tampered cookie rejected")

    # 3. wrong secret rejected
    var p3 = _parse_cookie_value(cv, "another-secret-value-0000000000000000")
    check(p3 == "", "wrong secret rejected")
    print("[PASS] 3. wrong secret rejected")

    # 4. malformed cookie value rejected
    var p4 = _parse_cookie_value("not-a-signed-cookie", secret)
    check(p4 == "", "malformed cookie rejected")
    print("[PASS] 4. malformed cookie rejected")

    # 4b. structural rejects: empty sid (leading dot), empty mac (trailing
    #     dot), truncated mac.  Each must read as "no session" — the
    #     boundary checks above the MAC verify were never exercised, and a
    #     dropped boundary turns into a silently accepted cookie.
    var dot_at = cv.find(".")
    check(
        _parse_cookie_value("." + String(cv[byte=dot_at + 1:]), secret) == "",
        "leading dot (empty sid) rejected",
    )
    check(
        _parse_cookie_value(sid + ".", secret) == "",
        "trailing dot (empty mac) rejected",
    )
    check(
        _parse_cookie_value(sid + "." + "AAAA", secret) == "",
        "truncated mac rejected",
    )
    print("[PASS] 4b. structural cookie rejects")

    # 4c. session ids: 128-bit lowercase hex, fresh per call.
    var nid1 = _new_sid()
    var nid2 = _new_sid()
    check(nid1.byte_length() == 32, "session id must be 32 hex chars")
    check(nid1 != nid2, "session ids must differ across calls")
    var hex_ok = True
    for i in range(nid1.byte_length()):
        var c = ord(nid1[byte=i])
        var is_digit = c >= 48 and c <= 57
        var is_lower = c >= 97 and c <= 102
        if not (is_digit or is_lower):
            hex_ok = False
    check(hex_ok, "session id must be lowercase hex")
    print("[PASS] 4c. session id shape")

    print()

    var client = _sess_app(secret)

    # 5. read-only request: no session created (lazy), no Set-Cookie
    var r0 = client.get("/get")
    check(body_text(r0) == "none", "no session → 'none'")
    check(r0.headers.get("Set-Cookie") == "", "read-only → no Set-Cookie")
    var r0id = client.get("/id")
    check(body_text(r0id) == "", "no session → empty id")
    print("[PASS] 5. session creation is lazy")

    # 6. create → persist across requests
    var r1 = client.get("/set")
    check(r1.status == 200, "set status 200")
    var sc1 = r1.headers.get("Set-Cookie")
    check(sc1 != "", "set → Set-Cookie present")
    var cv1 = _extract_cookie_value(sc1)
    check(cv1 != "", "cookie value extractable")
    var r2 = client.get("/get", headers=_cookie_headers(cv1))
    check(body_text(r2) == "42", "session data persists across requests")
    var r2b = client.get("/get", headers=_cookie_headers(cv1))
    check(body_text(r2b) == "42", "session data persists (idempotent read)")
    print("[PASS] 6. session persists across requests")

    # 7. destroy → store entry deleted + cookie expires
    var r7 = client.get("/set")
    var cv7 = _extract_cookie_value(r7.headers.get("Set-Cookie"))
    var r7b = client.get("/nuke", headers=_cookie_headers(cv7))
    check(r7b.status == 200, "nuke status 200")
    var sc7 = r7b.headers.get("Set-Cookie")
    check(sc7 != "" and sc7.find("Max-Age=0") >= 0, "destroy → expiring Set-Cookie")
    var r7c = client.get("/get", headers=_cookie_headers(cv7))
    check(body_text(r7c) == "none", "destroyed session is gone")
    print("[PASS] 7. destroy removes session and expires cookie")

    # 8. rotate → new id, old id invalid, data kept
    var r8 = client.get("/set")
    var cv8 = _extract_cookie_value(r8.headers.get("Set-Cookie"))
    var old_sid8 = cv8[byte=0:cv8.find(".")]
    var r8b = client.get("/rotate", headers=_cookie_headers(cv8))
    var sc8 = r8b.headers.get("Set-Cookie")
    var cv8n = _extract_cookie_value(sc8)
    check(cv8n != "" and cv8n != cv8, "rotate → new cookie value")
    var new_sid8 = cv8n[byte=0:cv8n.find(".")]
    check(new_sid8 != old_sid8, "rotate → new session id")
    var r8c = client.get("/get", headers=_cookie_headers(cv8))
    check(body_text(r8c) == "none", "old id invalid after rotate")
    var r8d = client.get("/get", headers=_cookie_headers(cv8n))
    check(body_text(r8d) == "42", "new id keeps session data")
    print("[PASS] 8. rotate issues new id and keeps data")

    var repeated_cookie = _extract_cookie_value(client.get("/set").headers.get("Set-Cookie"))
    var repeated = client.get("/rotate-twice", headers=_cookie_headers(repeated_cookie))
    var final_cookie = _extract_cookie_value(repeated.headers.get("Set-Cookie"))
    check(body_text(client.get("/get", headers=_cookie_headers(repeated_cookie))) == "none", "repeated rotate invalidates original cookie")
    var intermediate_cookie = _cookie_value(body_text(repeated), secret)
    check(body_text(client.get("/get", headers=_cookie_headers(intermediate_cookie))) == "none", "intermediate rotated id is never persisted")
    check(body_text(client.get("/get", headers=_cookie_headers(final_cookie))) == "42", "final rotated id preserves data")

    var destroyed_cookie = _extract_cookie_value(client.get("/set").headers.get("Set-Cookie"))
    var destroyed = client.get("/rotate-destroy", headers=_cookie_headers(destroyed_cookie))
    check(destroyed.headers.get("Set-Cookie").find("Max-Age=0") >= 0, "destroy dominates later rotate and touch")
    check(body_text(client.get("/get", headers=_cookie_headers(destroyed_cookie))) == "none", "rotate then destroy invalidates original cookie")
    var destroyed_rotated_cookie = _cookie_value(body_text(destroyed), secret)
    check(body_text(client.get("/get", headers=_cookie_headers(destroyed_rotated_cookie))) == "none", "destroy never persists rotated id")
    var fresh_destroyed = client.get("/rotate-destroy")
    check(fresh_destroyed.headers.get("Set-Cookie").find("Max-Age=0") >= 0, "destroy without an existing session expires cookie")
    print("[PASS] repeated rotation and rotation/destroy composition")

    # 9. lazy TTL expiry in the memory store
    #
    # The store is a Mojo cell owned by the install that created it (it
    # used to be a dict on ``sys._nova_session_mem``), so the expiry is
    # exercised on a store instance here rather than by reaching into a
    # process-global Python object.  ``ttl_sec=0`` is "already expired":
    # the entry is dropped when it is next read, not by a sweeper.
    var store = SessionMemory()
    var d9 = Dict[String, String]()
    d9["user"] = "42"
    store.set("sid-9", d9, 60)
    check(store.has("sid-9"), "a fresh entry is readable")
    store.set("sid-9-expired", d9, 0)
    check(
        not store.has("sid-9-expired"),
        "an expired entry is dropped on read (lazy TTL check)",
    )
    check(
        store.count() == 1,
        "and it is removed, not merely hidden — the first probe cleans up",
    )
    var got9 = store.get("sid-9")
    check(got9["user"] == "42", "the live entry survives the cleanup")
    print("[PASS] 9. expired session is dropped (lazy TTL)")

    print()

    # 10. the session cookie is Secure by default (V2-15)
    #
    # HttpOnly and SameSite=Lax were already on; `Secure` was the one
    # attribute left off, i.e. the session id was offered over plaintext
    # HTTP too. Flipping it is the cheap half of "don't leak the session
    # id on an unencrypted hop" and the expensive half is the honest
    # cost: over plain HTTP the browser refuses to store or return the
    # cookie, which on localhost reads as "cannot log in". `secure=False`
    # is the way back.
    var app_sec = Nova()
    _ = mount_session(app_sec, secret=secret)
    app_sec.get("/set", _set_h)
    var client_sec = TestClient.from_app(app_sec)
    var sc_sec = client_sec.get("/set").headers.get("Set-Cookie")
    check(
        sc_sec != "" and sc_sec.find("Secure") >= 0,
        "session cookie is Secure by default: " + sc_sec,
    )
    check(
        sc_sec.find("HttpOnly") >= 0,
        "control: HttpOnly is still there — the cookie did not become bare",
    )

    var app_plain = Nova()
    _ = mount_session(app_plain, secret=secret, secure=False)
    app_plain.get("/set", _set_h)
    var client_plain = TestClient.from_app(app_plain)
    var sc_plain = client_plain.get("/set").headers.get("Set-Cookie")
    check(
        sc_plain != "" and sc_plain.find("Secure") < 0,
        "secure=False takes it back off: " + sc_plain,
    )
    print("[PASS] 10. session cookie is Secure by default (opt-out: secure=False)")

    print()

    # 11. Redis-backed store (skipped when no Redis is reachable)
    print("--- 11. Redis store backend ---")
    var redis_ok = _probe_redis()
    if redis_ok:
        var rs = RedisSessionStore()
        _ = rs.set("t1", '{"d": {"user": "42"}, "e": 9999999999}', 60)
        var got = rs.get("t1")
        if got is not None:
            var g = got.value()
            check(String(g).find("42") >= 0, "redis payload intact")
        else:
            raise Error("redis get miss")
        _ = rs.delete("t1")
        var gone = rs.get("t1")
        check(gone is None, "redis delete removes key")
        rs.close()
        print("[PASS] 11. Redis store roundtrip")
    else:
        print("[SKIP] 11. Redis store (no Redis on 127.0.0.1:6379)")

    print()

    # 12. abandoned sessions are reclaimed (the memory store sweeps)
    #
    # Lazy expiry alone only frees a sid that is *read* again — the exact
    # thing an abandoned session never does.  Before the sweeper, 257
    # writes (1 live + 256 already expired) left 257 entries in the table
    # for the life of the process; traffic alone could grow it without
    # bound.  ``ttl_sec=0`` writes an entry that is expired the moment it
    # lands, so this needs no sleeping and no clock seam.
    var swept = SessionMemory()
    var d12 = Dict[String, String]()
    d12["user"] = "7"
    swept.set("live", d12, 3600)
    for i in range(4 * _SWEEP_EVERY):
        var gone = Dict[String, String]()
        gone["i"] = String(i)
        swept.set("gone-" + String(i), gone, 0)
    check(
        swept.count() <= _SWEEP_EVERY,
        "expired sessions do not pile up while writes keep coming: count="
        + String(swept.count()),
    )
    check(swept.has("live"), "the live session survives the periodic sweeps")
    var dropped = swept.sweep()
    check(dropped >= 1, "an explicit sweep finds the expired remainder")
    check(
        swept.count() == 1,
        "after the sweep only the live session is held: count="
        + String(swept.count()),
    )
    var kept = swept.get("live")
    check(kept["user"] == "7", "and its payload is intact across the sweep")

    # Control: a sweep over live entries must not drop any of them, or the
    # test above would pass on a store that simply empties itself.
    var all_live = SessionMemory()
    all_live.set("a", d12, 3600)
    all_live.set("b", d12, 3600)
    check(all_live.sweep() == 0, "control: sweeping live entries drops nothing")
    check(all_live.count() == 2, "control: and both are still held")
    print("[PASS] 12. abandoned sessions are reclaimed by the sweeper")

    print()
    print("ALL SESSION TESTS PASSED")
