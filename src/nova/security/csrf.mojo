"""CSRF protection middleware (Double-Submit Cookie pattern).

Implements stateless CSRF protection: the server generates a random
token, sets it as a cookie, and requires the client to echo it back
in a custom header (``X-CSRF-Token`` by default).  Safe methods
(``GET``, ``HEAD``, ``OPTIONS``, ``TRACE``) are not checked.

Usage::

    from nova.security.csrf import CsrfMiddleware

    var csrf = CsrfMiddleware()
    app.add_middleware(csrf.install()^)
"""

from flare.http import Response
from std.collections import List
from std.python import Python, PythonObject

from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.http.responses import json
from nova.middlewares._config import (
    _next_id, _mw_config_store, _mw_config_get,
)


# ── CsrfConfig ─────────────────────────────────────────────────────────


struct CsrfConfig(Movable, Copyable):
    """Configuration for ``CsrfMiddleware``."""

    var cookie_name: String
    var header_name: String
    var token_bytes: Int          # length of generated token (default 32)
    var safe_methods: List[String]
    var exempt_paths: List[String]  # paths excluded from CSRF check

    def __init__(out self) raises:
        self.cookie_name = "csrf_token"
        self.header_name = "X-CSRF-Token"
        self.token_bytes = 32
        self.safe_methods = List[String]()
        self.safe_methods.append("GET")
        self.safe_methods.append("HEAD")
        self.safe_methods.append("OPTIONS")
        self.safe_methods.append("TRACE")
        self.exempt_paths = List[String]()


# ── Helper: generate random token ──────────────────────────────────────


def _generate_token(n_bytes: Int) raises -> String:
    """Generate a cryptographically random hex token."""
    var _gen = Python.evaluate(
        "lambda n: __import__('secrets').token_hex(n)"
    )
    var py_token = _gen(PythonObject(n_bytes))
    return String(py_token)


# ── Helper: config → Python dict ───────────────────────────────────────


def _csrf_config_to_py(config: CsrfConfig) raises -> PythonObject:
    var d = Python.dict()
    var _set = Python.evaluate("lambda d,k,v: d.__setitem__(k,v)")

    _ = _set(d, PythonObject("cookie_name"), PythonObject(config.cookie_name))
    _ = _set(d, PythonObject("header_name"), PythonObject(config.header_name))
    _ = _set(d, PythonObject("token_bytes"), PythonObject(config.token_bytes))

    var safe = Python.list()
    for i in range(len(config.safe_methods)):
        _ = safe.append(PythonObject(config.safe_methods[i]))
    _ = _set(d, PythonObject("safe_methods"), safe)

    var exempt = Python.list()
    for i in range(len(config.exempt_paths)):
        _ = exempt.append(PythonObject(config.exempt_paths[i]))
    _ = _set(d, PythonObject("exempt_paths"), exempt)

    return d


# ── Middleware function ────────────────────────────────────────────────


def _csrf_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """CSRF middleware function."""
    var config = _mw_config_get("csrf")

    # Check if path is exempt
    var exempt_list = config.get("exempt_paths", Python.list())
    var _py_len = Python.evaluate("lambda x: len(x)")
    var n_exempt = Int(py=_py_len(exempt_list))
    for i in range(n_exempt):
        # req.url is the full URL; extract path after first '?' for comparison
        var req_path = req.url
        var qmark = req_path.find("?")
        if qmark != -1:
            var path_only = String(req_path[byte=0:qmark])
            req_path = path_only^
        if String(exempt_list[PythonObject(i)]) == req_path:
            return pipeline.next(req^)

    # Safe methods skip CSRF check
    var safe = config.get("safe_methods", Python.list())
    var n_safe = Int(py=_py_len(safe))
    for i in range(n_safe):
        if String(safe[PythonObject(i)]) == req.method:
            return pipeline.next(req^)

    # Extract token from cookie and header
    var cookie_name = String(config.get("cookie_name", PythonObject("csrf_token")))
    var header_name = String(config.get("header_name", PythonObject("X-CSRF-Token")))

    var cookie_token = req.cookie(cookie_name)
    var header_token = req.header(header_name)

    if cookie_token != "" and cookie_token == header_token:
        return pipeline.next(req^)

    var err_body = Python.dict()
    _ = err_body.__setitem__(
        "error", value=PythonObject("CSRF token missing or invalid"),
    )
    var err_json = String(Python.evaluate(
        "lambda d: __import__('json').dumps(d)"
    )(err_body))
    return json(err_json, status=403)


# ── Set-cookie helper for route handlers ───────────────────────────────


def csrf_set_cookie(var resp: Response, config: CsrfConfig) raises -> Response:
    """Attach a CSRF token cookie to the response.

    Call this in your GET handler that serves the form/page::

        def login_page(req) raises -> Response:
            var resp = html_response(login_html)
            return csrf_set_cookie(resp, csrf_config)
    """
    var token = _generate_token(config.token_bytes)
    var cookie = (
        config.cookie_name + "=" + token
        + "; Path=/; SameSite=Lax; HttpOnly=False"
    )
    resp.headers.append("Set-Cookie", cookie)
    return resp^


# ── CsrfMiddleware Builder ─────────────────────────────────────────────


struct CsrfMiddleware(Movable):
    """CSRF middleware builder."""

    var _config: CsrfConfig

    def __init__(out self) raises:
        self._config = CsrfConfig()

    def __init__(out self, config: CsrfConfig) raises:
        self._config = config.copy()

    def install(self) raises -> MiddlewareHandler:
        var py_config = _csrf_config_to_py(self._config)
        _mw_config_store("csrf", py_config)

        return MiddlewareHandler(_csrf_fn)
