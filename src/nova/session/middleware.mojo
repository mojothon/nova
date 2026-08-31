"""Server-side sessions for Nova — signed session cookies, pluggable stores.

Sessions live on the server (memory or Redis) while the browser only holds
an opaque signed cookie. The cookie value is ``<sid>.<b64url(hmac-sha256)>``,
so a tampered cookie is rejected before any store lookup happens.

Usage::

    from nova.app import Nova
    from nova.http import Response
    from nova.http.responses import text
    from nova.core.request import NovaRequest
    from nova.session import (
        mount_session, session_get, session_set,
        session_destroy, session_rotate,
    )

    var app = Nova()
    mount_session(app, secret="replace-with-a-long-random-secret")

    app.get("/login", _login)
    app.get("/me", _me)

    def _login(req: NovaRequest) raises -> Response:
        session_set(req, "user", PythonObject("42"))
        return text("logged in")

    def _me(req: NovaRequest) raises -> Response:
        var sess = session_get(req)
        var user = "guest"
        try:
            user = String(sess["user"])
        except:
            pass
        return text("hello " + user)
"""
from std.collections import List
from std.python import Python, PythonObject

from flare.crypto.hmac import (
    hmac_sha256,
    hmac_sha256_verify,
    base64url_encode,
    base64url_decode,
)

from nova.app import Nova
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.core.rand import random_hex
from nova.core.request import NovaRequest
from nova.http import Cookie, SameSite, Response, parse_cookie_header, set_cookie
from nova.middlewares._config import _mw_config_get, _mw_config_store, _next_id
from nova.session.store import _store_delete, _store_get, _store_set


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


# --- per-request state helpers (req.di is a shared Python dict) ----------


def _di_has(di: PythonObject, key: String) raises -> Bool:
    try:
        var _ = di[key]
        return True
    except:
        return False


def _di_set(di: PythonObject, key: String, value: PythonObject) raises:
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        di, PythonObject(key), value
    )


def _di_bool(di: PythonObject, key: String) raises -> Bool:
    try:
        var v = di[key]
        return Int(py=Python.int(Python.evaluate("int")(v))) != 0
    except:
        return False


# --- handler-side session API ---------------------------------------------


def session_get(req: NovaRequest) raises -> PythonObject:
    """Return the request's session data dict (read/write).

    The dict is created lazily on first access; a session is only persisted
    (and the cookie only set) once something is written via
    :func:`session_set` / :func:`session_touch`.
    """
    if not _di_has(req.di, "_nova_session_id"):
        _di_set(req.di, "_nova_session_id", PythonObject(""))
    return req.di["_nova_session_data"]


def session_set(req: NovaRequest, key: String, value: PythonObject) raises:
    """Write ``value`` under ``key`` in the session and mark it modified."""
    var data = session_get(req)
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        data, PythonObject(key), value
    )
    session_touch(req)


def session_touch(req: NovaRequest) raises:
    """Mark the session modified so it is persisted on response."""
    _di_set(req.di, "_nova_session_modified", PythonObject(True))


def session_destroy(req: NovaRequest) raises:
    """Destroy the session: the store entry is deleted and the cookie expires."""
    _di_set(req.di, "_nova_session_destroy", PythonObject(True))


def session_rotate(req: NovaRequest) raises:
    """Rotate the session id (defends against session-fixation attacks)."""
    var old = ""
    if _di_has(req.di, "_nova_session_id"):
        old = String(req.di["_nova_session_id"])
    var new = _new_sid()
    _di_set(req.di, "_nova_session_id", PythonObject(new))
    if old != "":
        _di_set(req.di, "_nova_session_old_id", PythonObject(old))
    _di_set(req.di, "_nova_session_rotate", PythonObject(True))


def session_id(req: NovaRequest) raises -> String:
    """Current session id (``""`` when the request has no session yet)."""
    if _di_has(req.di, "_nova_session_id"):
        return String(req.di["_nova_session_id"])
    return ""


# --- middleware -----------------------------------------------------------


def _session_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Load the signed session cookie, run the pipeline, then write back."""
    var config = _mw_config_get(
        String(Python.import_module("sys")._nova_mw_session_key)
    )
    var cookie_name = String(config["cookie_name"])
    var secret = String(config["secret"])
    var max_age = Int(py=Python.int(config["max_age"]))
    var secure = Int(py=Python.int(Python.evaluate("int")(config["secure"]))) != 0
    var http_only = (
        Int(py=Python.int(Python.evaluate("int")(config["http_only"]))) != 0
    )
    var same_site = String(config["same_site"])
    var backend = String(config["backend"])
    var redis = String(config["redis"])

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
    var data: PythonObject = Python.dict()
    var has_sid = False
    if sid != "":
        var loaded = _store_get(backend, sid, redis)
        if loaded is not None:
            data = loaded.value()
            has_sid = True
        else:
            sid = ""  # expired / unknown → treat as a brand-new session
    if has_sid:
        _di_set(req.di, "_nova_session_id", PythonObject(sid))
    _di_set(req.di, "_nova_session_data", data)

    var di = req.di  # shared Python dict reference (survives the move below)
    var resp = pipeline.next(req^)

    # 3. response phase — read flags from the shared dict
    var cur_sid = sid
    if _di_has(di, "_nova_session_id"):
        cur_sid = String(di["_nova_session_id"])
    var destroy = _di_bool(di, "_nova_session_destroy")
    if destroy:
        if cur_sid != "":
            _store_delete(backend, cur_sid, redis)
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
        var rotate = _di_bool(di, "_nova_session_rotate")
        var modified = _di_bool(di, "_nova_session_modified")
        if rotate or modified:
            if cur_sid == "":
                cur_sid = _new_sid()
            _store_set(backend, cur_sid, data, max_age, redis)
            if rotate and _di_has(di, "_nova_session_old_id"):
                var old = String(di["_nova_session_old_id"])
                if old != "" and old != cur_sid:
                    _store_delete(backend, old, redis)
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
    var http_only: Bool
    var same_site: String
    var backend: String
    var redis: String

    def __init__(
        out self,
        cookie_name: String = "sid",
        secret: String = "",
        max_age: Int = 604800,
        secure: Bool = False,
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
        var config = Python.dict()
        var _set = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")
        _ = _set(config, PythonObject("cookie_name"), PythonObject(self.cookie_name))
        _ = _set(config, PythonObject("secret"), PythonObject(self.secret))
        _ = _set(config, PythonObject("max_age"), Python.int(self.max_age))
        _ = _set(config, PythonObject("secure"), PythonObject(self.secure))
        _ = _set(config, PythonObject("http_only"), PythonObject(self.http_only))
        _ = _set(config, PythonObject("same_site"), PythonObject(self.same_site))
        _ = _set(config, PythonObject("backend"), PythonObject(self.backend))
        _ = _set(config, PythonObject("redis"), PythonObject(self.redis))
        var key = "session_" + String(_next_id())
        _mw_config_store(key, config)
        var sys_mod = Python.import_module("sys")
        sys_mod._nova_mw_session_key = PythonObject(key)
        return MiddlewareHandler(_session_fn)


def mount_session(
    mut app: Nova,
    cookie_name: String = "sid",
    secret: String = "",
    max_age: Int = 604800,
    secure: Bool = False,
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
