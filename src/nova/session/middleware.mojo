"""Server-side sessions for Nova — signed session cookies, pluggable stores.

Sessions live on the server (memory or Redis) while the browser only holds
an opaque signed cookie. The cookie value is ``<sid>.<b64url(hmac-sha256)>``,
so a tampered cookie is rejected before any store lookup happens.

The data itself is Mojo: a flat ``Dict[String, String]`` in ``req.scope``,
encoded as one JSON object by the store. ``session_get`` / ``session_set``
still speak ``PythonObject`` for 1.0 compatibility, but they are a bridge
over that Mojo state — new code should use ``session_get_str`` /
``session_set_str`` and never touch CPython.

Usage::

    from nova.app import Nova
    from nova.http import Response
    from nova.http.responses import text
    from nova.core.request import NovaRequest
    from nova.session import (
        mount_session, session_get_str, session_set_str,
        session_destroy, session_rotate,
    )

    var app = Nova()
    mount_session(app, secret="replace-with-a-long-random-secret")

    app.get("/login", _login)
    app.get("/me", _me)

    def _login(req: NovaRequest) raises -> Response:
        session_set_str(req, "user", "42")
        return text("logged in")

    def _me(req: NovaRequest) raises -> Response:
        var user = session_get_str(req, "user")
        if user:
            return text("hello " + user.value())
        return text("hello guest")
"""
from std.collections import Dict, List, Optional
from std.python import Python, PythonObject

from flare.crypto.hmac import (
    hmac_sha256,
    hmac_sha256_verify,
    base64url_encode,
    base64url_decode,
)

from nova.app import Nova
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.core.rand import random_hex
from nova.core.request import NovaRequest
from nova.core.scope import RequestScope
from nova.http import Cookie, SameSite, Response, parse_cookie_header, set_cookie
from nova.middlewares.configs import SessionConfig, middleware_config_session
from nova.session.store import (
    SessionMemory,
    _store_delete,
    _store_get,
    _store_set,
)


def _to_bytes(s: String) -> List[UInt8]:
    """Convert a Mojo ``String`` to ``List[UInt8]`` byte-by-byte."""
    var n = s.byte_length()
    var out = List[UInt8](capacity=n)
    var p = s.unsafe_ptr()
    for i in range(n):
        out.append(p[unsafe_offset=i])
    return out^


def _sign(sid: String, secret: String) raises -> String:
    """b64url(hmac_sha256(secret, sid))."""
    return base64url_encode(hmac_sha256(_to_bytes(secret), _to_bytes(sid)))


def _cookie_value(sid: String, secret: String) raises -> String:
    """Serialised signed cookie: ``sid.signature``."""
    return sid + "." + _sign(sid, secret)


def _parse_cookie_value(value: String, secret: String) raises -> String:
    """Verify a signed cookie value and return its session id (``""`` if invalid)."""
    var dot = value.find(".")
    if dot <= 0 or dot + 1 >= value.byte_length():
        return ""
    var sid = String(value[byte=0:dot])
    var mac = base64url_decode(String(value[byte=dot + 1:]))
    if len(mac) != 32:
        return ""
    if not hmac_sha256_verify(_to_bytes(secret), _to_bytes(sid), mac):
        return ""
    return sid


def _new_sid() raises -> String:
    """128-bit random session id as 32 lowercase hex chars."""
    return random_hex(16)


# --- per-request state (req.scope, not a Python dict) ---------------------
#
# The session used to carry its id, data and flags in ``req.di`` — which
# meant every request with sessions mounted had to build a Python dict and
# cross into CPython.  It now lives in ``req.scope``: typed Mojo slots,
# reserved ``_nova_session.*`` keys, and session data in the string slot
# under a ``_nova_session.data.`` prefix.

comptime _S_READY = "_nova_session.ready"
comptime _S_ID = "_nova_session.id"
comptime _S_OLD_ID = "_nova_session.old_id"
comptime _S_MODIFIED = "_nova_session.modified"
comptime _S_DESTROY = "_nova_session.destroy"
comptime _S_ROTATE = "_nova_session.rotate"
comptime _S_BRIDGE = "_nova_session.bridge"
comptime _S_DATA = "_nova_session.data."


def _session_scope(req: NovaRequest) raises -> RequestScope:
    """The scope of a request that went through the session middleware.

    The middleware sets ``_S_READY`` before the handler runs, so calling
    any of these on a request that never saw ``mount_session`` is a wiring
    mistake and gets a named error instead of silently reading an empty
    session.
    """
    if not req.scope.bool_or(_S_READY, False):
        raise Error(
            "session: no session middleware on this request — mount_session()"
            " must be registered before the handler runs"
        )
    return req.scope


def _data_from_scope(scope: RequestScope) raises -> Dict[String, String]:
    """Collect the ``_nova_session.data.*`` entries of ``scope``."""
    var all = scope.strings()
    var out = Dict[String, String]()
    var n = _S_DATA.byte_length()
    for k in all.keys():
        if k.byte_length() > n and k[byte=0:n] == _S_DATA:
            out[String(k[byte=n:])] = all[k]
    return out^


# --- handler-side session API ---------------------------------------------


def session_data(req: NovaRequest) raises -> Dict[String, String]:
    """The whole session as a flat string dict (a copy)."""
    return _data_from_scope(_session_scope(req))


def session_get_str(req: NovaRequest, key: String) raises -> Optional[String]:
    """Read a session value; empty when absent.

    This is the Python-free way to read a session: nothing here crosses
    into CPython.
    """
    return _session_scope(req).get_string(_S_DATA + key)


def session_set_str(req: NovaRequest, key: String, value: String) raises:
    """Write ``value`` under ``key`` and mark the session modified.

    A session is only persisted (and the cookie only set) once something
    is written through this or :func:`session_touch`.
    """
    var scope = _session_scope(req)
    scope.set_string(_S_DATA + key, value)
    scope.set_bool(_S_MODIFIED, True)
    _bridge_write(scope, key, value)


def session_del_str(req: NovaRequest, key: String) raises:
    """Remove ``key`` from the session and mark it modified."""
    var scope = _session_scope(req)
    scope.del_string(_S_DATA + key)
    scope.set_bool(_S_MODIFIED, True)
    _bridge_delete(scope, key)


def session_get(req: NovaRequest) raises -> PythonObject:
    """Return the request's session data as a Python dict (legacy bridge).

    Session data is Mojo (:func:`session_data`); this builds a Python dict
    from it so handlers written against the 1.0 API keep working.  It is a
    bridge over that state, not a second source of truth:

    * values come back as text — ``"42"``, ``"True"`` — because text is
      what the store keeps;
    * writes made through it are folded back when the session is
      persisted, which — as before — needs :func:`session_touch`;
    * keys *deleted* through it are not folded back; use
      :func:`session_del_str`.

    New code should reach for :func:`session_get_str` and stay on the
    Mojo side entirely.
    """
    var scope = _session_scope(req)
    if not scope.has_object(_S_BRIDGE):
        var d = Python.dict()
        var data = _data_from_scope(scope)
        for k in data.keys():
            _ = d.__setitem__(PythonObject(k), value=PythonObject(data[k]))
        scope.set_object(_S_BRIDGE, d)
    return scope.get_object(_S_BRIDGE).value()


def session_set(req: NovaRequest, key: String, value: PythonObject) raises:
    """Write ``value`` (stored as text) under ``key`` and mark modified."""
    session_set_str(req, key, String(value))


def _bridge_write(scope: RequestScope, key: String, value: String) raises:
    """Keep an already-materialised Python bridge in sync (legacy only)."""
    var bridge = scope.get_object(_S_BRIDGE)
    if bridge:
        _ = bridge.value().__setitem__(PythonObject(key), value=PythonObject(value))


def _bridge_delete(scope: RequestScope, key: String) raises:
    """Mirror a deletion into the Python bridge (legacy only)."""
    var bridge = scope.get_object(_S_BRIDGE)
    if bridge:
        try:
            _ = bridge.value().pop(PythonObject(key))
        except:
            pass


def _bridge_merge(scope: RequestScope, mut data: Dict[String, String]) raises:
    """Fold a Python bridge back into the Mojo session data.

    Only reached when the handler used :func:`session_get`; keys added or
    changed that way are picked up here, deletions are not.
    """
    var bridge = scope.get_object(_S_BRIDGE)
    if not bridge:
        return
    var builtins = Python.import_module("builtins")
    var d = bridge.value()
    var keys = builtins.list(d.keys())
    var n = Int(py=Python.int(builtins.len(keys)))
    for i in range(n):
        var k = String(keys[i])
        data[k] = String(d.__getitem__(PythonObject(k)))


def session_touch(req: NovaRequest) raises:
    """Mark the session modified so it is persisted on response."""
    _session_scope(req).set_bool(_S_MODIFIED, True)


def session_destroy(req: NovaRequest) raises:
    """Destroy the session: the store entry is deleted and the cookie expires."""
    _session_scope(req).set_bool(_S_DESTROY, True)


def session_rotate(req: NovaRequest) raises:
    """Rotate the session id (defends against session-fixation attacks)."""
    var scope = _session_scope(req)
    var old = scope.string_or(_S_ID, "")
    var new = _new_sid()
    scope.set_string(_S_ID, new)
    if old != "" and not scope.bool_or(_S_ROTATE, False):
        scope.set_string(_S_OLD_ID, old)
    scope.set_bool(_S_ROTATE, True)


def session_id(req: NovaRequest) raises -> String:
    """Current session id (``""`` when the request has no session yet)."""
    return req.scope.string_or(_S_ID, "")


# --- middleware -----------------------------------------------------------


def _session_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Load the signed session cookie, run the pipeline, then write back."""
    var config = pipeline.cfg().value()[].session.copy()
    var cookie_name = config.cookie_name
    var secret = config.secret
    var max_age = config.max_age
    var secure = config.secure
    var http_only = config.http_only
    var same_site = config.same_site
    var backend = config.backend
    var redis = config.redis
    var mem = config.mem

    # 1. read + verify the signed cookie
    var sid = ""
    var raw = req.header("Cookie")
    if raw != "":
        var cookies = parse_cookie_header(raw)
        for i in range(len(cookies)):
            if cookies[i].name == cookie_name:
                sid = _parse_cookie_value(cookies[i].value, secret)
                break

    # 2. load session data (or start empty)
    var data = Dict[String, String]()
    var has_sid = False
    if sid != "":
        has_sid = _store_get(backend, sid, redis, mem, data)
        if not has_sid:
            sid = ""  # expired / unknown → treat as a brand-new session

    # The scope handle is Copyable: this copy survives the move below, so
    # the response phase still sees what the handler wrote.
    var scope = req.scope
    scope.set_bool(_S_READY, True)
    if has_sid:
        scope.set_string(_S_ID, sid)
    for k in data.keys():
        scope.set_string(_S_DATA + k, data[k])

    var resp = pipeline.next(req^)

    # 3. response phase — read flags from the shared scope
    # Handler writes land in the scope (Mojo API) or in the Python bridge
    # (legacy API); the bridge is merged on top, so both are persisted.
    data = _data_from_scope(scope)
    _bridge_merge(scope, data)
    var cur_sid = scope.string_or(_S_ID, "")
    var destroy = scope.bool_or(_S_DESTROY, False)
    if destroy:
        if cur_sid != "":
            _store_delete(backend, cur_sid, redis, mem)
        var old = scope.string_or(_S_OLD_ID, "")
        if old != "" and old != cur_sid:
            _store_delete(backend, old, redis, mem)
        set_cookie(
            resp,
            Cookie(
                cookie_name,
                "",
                max_age=0,
                path="/",
                secure=secure,
                http_only=http_only,
                same_site=same_site,
            ),
        )
    else:
        var rotate = scope.bool_or(_S_ROTATE, False)
        var modified = scope.bool_or(_S_MODIFIED, False)
        if rotate or modified:
            if cur_sid == "":
                cur_sid = _new_sid()
            _store_set(backend, cur_sid, data, max_age, redis, mem)
            if rotate:
                var old = scope.string_or(_S_OLD_ID, "")
                if old != "" and old != cur_sid:
                    _store_delete(backend, old, redis, mem)
            set_cookie(
                resp,
                Cookie(
                    cookie_name,
                    _cookie_value(cur_sid, secret),
                    max_age=max_age,
                    path="/",
                    secure=secure,
                    http_only=http_only,
                    same_site=same_site,
                ),
            )
    return resp^


struct SessionMiddleware(Copyable, Movable):
    """Configures and installs the session handler.

    Constructor args mirror :func:`mount_session`; call :meth:`install` to
    obtain a ``MiddlewareHandler`` and register it with ``app.add_middleware``.
    """

    var cookie_name: String
    var secret: String
    var max_age: Int
    var secure: Bool
    """``Secure`` on the session cookie. On by default since 2.0 — over
    plain HTTP the browser then refuses to store or return the cookie,
    which on ``localhost`` shows up as "cannot log in"; that is the
    honest cost, and ``secure=False`` takes it back off."""

    var http_only: Bool
    var same_site: String
    var backend: String
    var redis: String

    def __init__(
        out self,
        cookie_name: String = "sid",
        secret: String = "",
        max_age: Int = 604800,
        secure: Bool = True,
        http_only: Bool = True,
        same_site: String = SameSite.LAX,
        backend: String = "memory",
        redis: String = "127.0.0.1:6379",
    ):
        self.cookie_name = cookie_name
        self.secret = secret
        self.max_age = max_age
        self.secure = secure
        self.http_only = http_only
        self.same_site = same_site
        self.backend = backend
        self.redis = redis

    def install(mut self) raises -> MiddlewareHandler:
        """Register this session middleware and return the handler."""
        if self.secret == "":
            raise Error(
                "session: 'secret' is required — pass a random value of at "
                + "least 32 chars (e.g. from an env var)"
            )
        var config = SessionConfig(
            self.cookie_name,
            self.secret,
            self.max_age,
            self.secure,
            self.http_only,
            self.same_site,
            self.backend,
            self.redis,
        )
        # One store per install: the memory backend used to be a single
        # ``sys``-slot dict shared by every app in the process.
        if self.backend == "memory":
            config.mem = Optional(SessionMemory().raw())
        return MiddlewareHandler(
            _session_fn, middleware_config_session(config^)
        )


def mount_session(
    mut app: Nova,
    cookie_name: String = "sid",
    secret: String = "",
    max_age: Int = 604800,
    secure: Bool = True,
    http_only: Bool = True,
    same_site: String = SameSite.LAX,
    backend: String = "memory",
    redis: String = "127.0.0.1:6379",
) raises -> MiddlewareHandler:
    """Register the session middleware on ``app``.

    The browser keeps only an opaque signed cookie (default name ``sid``);
    the actual data lives server-side. ``secret`` is mandatory — a leaked or
    fixed secret lets an attacker forge sessions, so derive it from an env
    var or a secrets manager and rotate it periodically.

    Backends:

    * ``memory`` (default): per-process dict, lost on restart, not shared
      across workers.
    * ``redis``: shared store keyed ``nova:session:<sid>``; required for
      multi-worker / multi-node deployments.

    Handlers interact through the helper functions in this module:
    :func:`session_get` / :func:`session_set` / :func:`session_touch` /
    :func:`session_destroy` / :func:`session_rotate` / :func:`session_id`.
    """
    if secret == "":
        raise Error(
            "session: 'secret' is required — pass a random value of at "
            + "least 32 chars (e.g. from an env var)"
        )
    var mw = SessionMiddleware(
        cookie_name,
        secret,
        max_age,
        secure,
        http_only,
        same_site,
        backend,
        redis,
    )
    var handler = mw.install()
    app.add_middleware(handler^)
    return MiddlewareHandler(_session_fn)
