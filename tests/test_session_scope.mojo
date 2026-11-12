"""Sessions over ``req.scope``: the Mojo half of the session API.

Two claims are being pinned down here, and both are of the kind that
rots quietly:

1. **The session no longer needs CPython.**  It used to carry its id,
   data and flags in ``req.di`` — one Python dict per request, which is
   what made "mounting sessions" and "touching Python" the same thing.
   It now lives in ``req.scope``, so the tripwire is not "the values
   round-trip" (they did before) but that ``req.di`` is **never
   materialised** on a request that only uses the Mojo API.

2. **The memory store belongs to the install.**  It used to be a Python
   dict parked on ``sys._nova_session_mem``: one store per *process*,
   shared by every app running in it — so session A could read session
   B's data as long as they agreed on the secret.  Two apps in one
   process must now keep their sessions apart.

Plus the 1.0 ``session_get`` / ``session_set`` pair, which is a bridge
over the Mojo state rather than a second source of truth: values read
through it, and writes made through it are folded back on response.

Run: pixi run mojo run -I src tests/test_session_scope.mojo
"""

from std.collections import Dict
from std.python import PythonObject

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.core.scope import RequestScope
from nova.http import HeaderMap, Response
from nova.http.responses import text
from nova.session import (
    mount_session,
    session_data,
    session_del_str,
    session_get,
    session_get_str,
    session_id,
    session_set_str,
    session_touch,
)
from nova.testing.client import TestClient, body_text
from nova.testing.check import check

comptime _SECRET = "test-secret-0123456789abcdef0123456789abcdef"


# ── handlers ──────────────────────────────────────────────────────


def _set_str_h(req: NovaRequest) raises -> Response:
    session_set_str(req, "user", "42")
    session_set_str(req, "admin", "true")
    return text("set")


def _get_str_h(req: NovaRequest) raises -> Response:
    var user = session_get_str(req, "user")
    if user:
        return text(user.value())
    return text("none")


def _del_str_h(req: NovaRequest) raises -> Response:
    session_del_str(req, "admin")
    return text("deleted")


def _data_h(req: NovaRequest) raises -> Response:
    var data = session_data(req)
    var out = ""
    for k in data.keys():
        out += k + "=" + data[k] + ";"
    return text(out)


def _di_h(req: NovaRequest) raises -> Response:
    """Uses the Mojo session API, then reports whether ``req.di`` exists."""
    session_set_str(req, "user", "42")
    return text("no-di" if not req.di_ready() else "di")


def _bridge_h(req: NovaRequest) raises -> Response:
    var sess = session_get(req)
    var user = "none"
    try:
        user = String(sess["user"])
    except:
        pass
    return text(user)


def _bridge_write_h(req: NovaRequest) raises -> Response:
    """The legacy pattern: mutate the Python dict, then say so."""
    var sess = session_get(req)
    _ = sess.__setitem__(PythonObject("plan"), value=PythonObject("pro"))
    session_touch(req)
    return text("bridged")


def _id_h(req: NovaRequest) raises -> Response:
    return text(session_id(req))


def _no_mw_h(req: NovaRequest) raises -> Response:
    try:
        var _ = session_get_str(req, "user")
        return text("reached")
    except:
        return text("raised")


# ── helpers ───────────────────────────────────────────────────────


def _sess_app() raises -> TestClient:
    var app = Nova()
    _ = mount_session(app, secret=_SECRET)
    app.get("/set", _set_str_h)
    app.get("/get", _get_str_h)
    app.get("/del", _del_str_h)
    app.get("/data", _data_h)
    app.get("/di", _di_h)
    app.get("/bridge", _bridge_h)
    app.get("/bridge-write", _bridge_write_h)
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


# ── cases ─────────────────────────────────────────────────────────


def case_scope_typed_slots() raises:
    """One dict per type: a key lives in the slot it was written to."""
    var scope = RequestScope()
    scope.set_string("tenant.slug", "acme")
    scope.set_int("tenant.seats", 7)
    scope.set_bool("tenant.trial", True)

    check(
        scope.string_or("tenant.slug", "") == "acme",
        "a string reads back through the string slot",
    )
    check(
        not scope.get_int("tenant.slug"),
        "and is not visible through the int slot — no silent coercion",
    )
    check(scope.int_or("tenant.seats", 0) == 7, "ints round-trip")
    check(scope.bool_or("tenant.trial", False), "bools round-trip")
    check(
        scope.has("tenant.seats") and not scope.has("tenant.nope"),
        "has() looks across every slot",
    )
    scope.del_string("tenant.slug")
    check(
        not scope.get_string("tenant.slug"),
        "del_string drops the value, absent keys are not an error",
    )
    check(scope.int_or("tenant.seats", 0) == 7, "and leaves the other slots alone")


def case_scope_copies_alias() raises:
    """A copy is the same state — what lets middleware read after the move.

    ``_session_fn`` copies ``req.scope`` before ``pipeline.next(req^)``
    and reads the handler's writes from that copy afterwards.  If copies
    ever became independent, sessions would silently stop persisting.
    """
    var a = RequestScope()
    var b = a
    b.set_string("written.by", "handler")
    check(
        a.string_or("written.by", "") == "handler",
        "a copy of the scope shares the same slots",
    )


def case_session_mojo_api_persists() raises:
    """The Mojo API round-trips through the store like the Python one did."""
    var client = _sess_app()

    var r1 = client.get("/set")
    check(r1.status == 200, "set returns 200")
    var cv = _extract_cookie_value(r1.headers.get("Set-Cookie"))
    check(cv != "", "writing a session issues a signed cookie")

    var r2 = client.get("/get", headers=_cookie_headers(cv))
    check(body_text(r2) == "42", "session_get_str reads the value back")

    var r3 = client.get("/data", headers=_cookie_headers(cv))
    check(
        body_text(r3).find("user=42") >= 0,
        "session_data is the whole flat dict",
    )

    var r4 = client.get("/del", headers=_cookie_headers(cv))
    check(r4.status == 200, "del returns 200")
    var r5 = client.get("/data", headers=_cookie_headers(cv))
    check(
        body_text(r5).find("admin") < 0 and body_text(r5).find("user=42") >= 0,
        "session_del_str removes exactly that key",
    )


def case_session_never_materialises_di() raises:
    """The point of the whole move: no Python dict per request.

    Before ``req.scope`` existed, mounting sessions meant every request
    built ``req.di`` (two Python dicts) — that is what the H3 reactor's
    GIL plumbing was protecting.  A request that only uses the Mojo
    session API must leave ``req.di`` untouched.
    """
    var client = _sess_app()
    var r = client.get("/di")
    check(
        body_text(r) == "no-di",
        "a Mojo-only session request never materialises req.di",
    )


def case_legacy_bridge_round_trips() raises:
    """``session_get`` / ``session_set`` stay wired to the same state."""
    var client = _sess_app()

    var r1 = client.get("/set")
    var cv = _extract_cookie_value(r1.headers.get("Set-Cookie"))
    var r2 = client.get("/bridge", headers=_cookie_headers(cv))
    check(
        body_text(r2) == "42",
        "the 1.0 Python getter reads what the Mojo setter wrote",
    )

    var r3 = client.get("/bridge-write", headers=_cookie_headers(cv))
    check(r3.status == 200, "legacy write + touch returns 200")
    var r4 = client.get("/data", headers=_cookie_headers(cv))
    check(
        body_text(r4).find("plan=pro") >= 0,
        "writes made through the Python dict are folded back on response",
    )


def case_memory_store_is_per_install() raises:
    """Two installs, two stores — the old one was per process."""
    var a = _sess_app()
    var b = _sess_app()

    var r1 = a.get("/set")
    var cv = _extract_cookie_value(r1.headers.get("Set-Cookie"))
    var r2 = a.get("/get", headers=_cookie_headers(cv))
    check(body_text(r2) == "42", "app A reads its own session")

    var r3 = b.get("/get", headers=_cookie_headers(cv))
    check(
        body_text(r3) == "none",
        "app B cannot read A's session — the memory store belongs to the"
        " install that created it, not to the process",
    )


def case_session_api_without_middleware_raises() raises:
    """Calling the session API on an unmounted app is a named error."""
    var app = Nova()
    app.get("/scope", _no_mw_h)
    app.get("/id", _id_h)
    var client = TestClient.from_app(app)

    var r = client.get("/scope")
    check(
        body_text(r) == "raised",
        "session_get_str raises when no session middleware is mounted",
    )
    var r2 = client.get("/id")
    check(
        body_text(r2) == "",
        "session_id stays quiet and returns '' in the same situation",
    )


def case_defaults_clear_absent_del_and_snapshot() raises:
    """Defaults fire only on absence; clear empties every slot and lives on.

    ``*_or`` is the read API handlers lean on: the fallback must fire
    for a missing key — and a stored ``False`` must not be confused with
    the default (the existing case only stores ``True``).  ``has`` is
    the whole-scope probe: it has to see all four slots, not just the
    strings.  ``del_*`` on an absent key is a documented no-op.  And
    ``clear`` drops every slot while the scope keeps working — plus
    ``strings()`` really hands back the contents, not empty stubs.
    """
    var s = RequestScope()

    # 1. The fallback fires for missing keys in every typed slot.
    check(
        s.string_or("missing.s", "fallback") == "fallback",
        "string_or falls back when the key is absent",
    )
    check(
        s.int_or("missing.i", 42) == 42,
        "int_or falls back when the key is absent",
    )
    check(s.bool_or("missing.b", True), "bool_or falls back when absent")

    # 2. A stored False is a value, not the default.
    s.set_bool("k.b", False)
    check(
        not s.bool_or("k.b", True),
        "a stored False must not read as the default",
    )

    # 3. has() sees all four slots.
    s.set_string("k.s", "v")
    s.set_int("k.i", 1)
    s.set_object("k.o", PythonObject("py"))
    check(s.has("k.s"), "has sees strings")
    check(s.has("k.i"), "has sees ints")
    check(s.has("k.b"), "has sees bools")
    check(s.has("k.o"), "has sees objects")
    check(not s.has("k.nope"), "has is False for a genuinely absent key")

    # 4. del_* on an absent key is a no-op.
    s.del_string("absent.s")
    s.del_int("absent.i")
    s.del_bool("absent.b")
    s.del_object("absent.o")

    # 5. strings() hands back the real contents.
    var snap = s.strings()
    check(
        snap["k.s"] == "v",
        "the string snapshot carries the stored values",
    )

    # 6. clear() empties every slot; the scope stays usable.
    s.clear()
    check(not s.has("k.s"), "clear drops strings")
    check(not s.has("k.i"), "clear drops ints")
    check(not s.has("k.b"), "clear drops bools")
    check(not s.has("k.o"), "clear drops objects")
    s.set_string("after.clear", "yes")
    check(
        s.string_or("after.clear", "no") == "yes",
        "the scope is still writable after clear",
    )


def main() raises:
    print()
    print("=== Nova Sessions over req.scope ===")
    print()

    case_scope_typed_slots()
    case_scope_copies_alias()
    case_defaults_clear_absent_del_and_snapshot()
    case_session_mojo_api_persists()
    case_session_never_materialises_di()
    case_legacy_bridge_round_trips()
    case_memory_store_is_per_install()
    case_session_api_without_middleware_raises()

    print()
    print("all session-scope cases passed")
