"""CORSMiddleware — Cross-Origin Resource Sharing for Nova.

Implements the algorithmic core of the CORS protocol (Fetch Living
Standard paragraph 3.2 / RFC 6454):

- Inbound ``Origin`` checked against ``allow_origins``.
- ``OPTIONS`` preflight with ``Access-Control-Request-Method`` is
  short-circuited before the handler runs.
- Simple requests reach the handler; CORS headers are attached to
  the outbound response.
- ``allow_credentials=True`` switches off wildcard ``*`` semantics
  (spec requirement: exact origin echo).

Usage::

    var cors = CORSMiddleware.permissive()
    app.add_middleware(cors.install()^)
"""

from nova.http import Response
from std.collections import List
from std.python import Python, PythonObject

from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.http.responses import json
from nova.middlewares._config import (
    _next_id, _mw_config_store, _mw_config_get, _py_bool_val, _py_bool_from_obj,
)


# ── CorsConfig ───────────────────────────────────────────────────────────────

struct CorsConfig(Movable, Copyable):
    """Configuration for ``CORSMiddleware``.

    Default: deny everything (empty ``allowed_origins``). Use the
    named-arg constructor or ``CorsConfig.permissive()`` for dev.
    """

    var allowed_origins: List[String]
    """Origins permitted for cross-origin requests. ``["*"]`` is wildcard."""

    var allowed_methods: List[String]
    """Methods in ``Access-Control-Allow-Methods`` on preflight."""

    var allowed_headers: List[String]
    """Headers in ``Access-Control-Allow-Headers`` on preflight.
    Empty → echo ``Access-Control-Request-Headers``."""

    var exposed_headers: List[String]
    """Headers in ``Access-Control-Expose-Headers`` on actual responses."""

    var max_age: Int
    """``Access-Control-Max-Age`` in seconds. Default 86400 (24h)."""

    var allow_credentials: Bool
    """When True, sets ``Access-Control-Allow-Credentials: true``;
    wildcard origin is NOT used (spec requirement)."""

    def __init__(out self):
        self.allowed_origins = List[String]()
        self.allowed_methods = List[String]()
        self.allowed_methods.append("GET")
        self.allowed_methods.append("HEAD")
        self.allowed_methods.append("POST")
        self.allowed_headers = List[String]()
        self.allowed_headers.append("Content-Type")
        self.allowed_headers.append("Authorization")
        self.exposed_headers = List[String]()
        self.max_age = 86400
        self.allow_credentials = False

    @staticmethod
    def permissive() -> CorsConfig:
        """Wildcard-everything config for local dev / public APIs."""
        var c = CorsConfig()
        c.allowed_origins.append("*")
        c.allowed_methods.append("PUT")
        c.allowed_methods.append("DELETE")
        c.allowed_methods.append("PATCH")
        c.allowed_methods.append("OPTIONS")
        return c^


# ── Helpers ──────────────────────────────────────────────────────────────────

def _origin_allowed(origin: String, config: PythonObject) raises -> Bool:
    """Check if *origin* is in config's ``allowed_origins`` list."""
    if origin.byte_length() == 0:
        return False
    var origins = config["allowed_origins"]
    for i in range(Int(py=Python.int(Python.evaluate("len")(origins)))):
        var entry = String(origins[i])
        if entry == "*":
            return not _py_bool_from_obj(
                config.get("allow_credentials", PythonObject(False))
            )
        if entry == origin:
            return True
    return False


def _join_parts(parts: PythonObject, sep: String) raises -> String:
    """Join a Python list of strings with *sep* into a Mojo String."""
    return String(Python.evaluate("lambda p,s: s.join(p)")(parts, PythonObject(sep)))


def _config_to_py(config: CorsConfig) raises -> PythonObject:
    """Serialize *config* to a Python dict for sys-module storage."""
    var d = Python.dict()
    var _set = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")

    var origins = Python.list()
    for i in range(len(config.allowed_origins)):
        _ = origins.append(config.allowed_origins[i])
    _ = _set(d, PythonObject("allowed_origins"), origins)

    var methods = Python.list()
    for i in range(len(config.allowed_methods)):
        _ = methods.append(config.allowed_methods[i])
    _ = _set(d, PythonObject("allowed_methods"), methods)

    var headers = Python.list()
    for i in range(len(config.allowed_headers)):
        _ = headers.append(config.allowed_headers[i])
    _ = _set(d, PythonObject("allowed_headers"), headers)

    var exposed = Python.list()
    for i in range(len(config.exposed_headers)):
        _ = exposed.append(config.exposed_headers[i])
    _ = _set(d, PythonObject("exposed_headers"), exposed)

    _ = _set(d, PythonObject("max_age"), Python.int(config.max_age))
    _ = _set(d, PythonObject("allow_credentials"), _py_bool_val(config.allow_credentials))

    return d


# ── Middleware function ──────────────────────────────────────────────────────

def _cors_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """CORS middleware function — reads its own instance's config."""
    var config = _mw_config_get(pipeline.current_config_key())

    var origin = req.header("Origin")

    # Preflight detection
    var acrm = req.header("Access-Control-Request-Method")
    var acrh = req.header("Access-Control-Request-Headers")
    var is_preflight = req.method == "OPTIONS" and acrm != ""

    if origin == "":
        # Same-origin or non-CORS request
        return pipeline.next(req^)

    if not _origin_allowed(origin, config):
        if is_preflight:
            return _json_empty(403)
        return pipeline.next(req^)

    if is_preflight:
        return _handle_preflight(origin, acrh, config)

    # Actual request — run handler, then stamp CORS headers
    var resp = pipeline.next(req^)
    _stamp_cors_headers(resp, origin, config)
    return resp^


def _handle_preflight(
    origin: String, acrh: String, config: PythonObject
) raises -> Response:
    """Build a 204 preflight response with full CORS headers."""
    var resp = _json_empty(204)

    _stamp_cors_headers(resp, origin, config)

    # Allow-Methods
    resp.headers.set(
        "Access-Control-Allow-Methods",
        _join_parts(config["allowed_methods"], ", "),
    )

    # Allow-Headers
    var allowed_headers = config["allowed_headers"]
    if Python.int(Python.evaluate("len")(allowed_headers)) == 0:
        if acrh != "":
            resp.headers.set("Access-Control-Allow-Headers", acrh)
    else:
        resp.headers.set(
            "Access-Control-Allow-Headers",
            _join_parts(allowed_headers, ", "),
        )

    # Max-Age
    resp.headers.set(
        "Access-Control-Max-Age",
        String(Python.int(config["max_age"])),
    )

    return resp^


def _stamp_cors_headers(
    mut resp: Response, origin: String, config: PythonObject
) raises:
    """Attach CORS response headers to *resp*."""
    var allow_credentials = _py_bool_from_obj(
        config.get("allow_credentials", PythonObject(False))
    )
    var allow_value: String

    if allow_credentials:
        allow_value = origin
        resp.headers.set("Access-Control-Allow-Credentials", "true")
    else:
        var origins = config["allowed_origins"]
        var n_origins = Python.int(Python.evaluate("len")(origins))
        if n_origins == 1 and String(origins[0]) == "*":
            allow_value = "*"
        elif n_origins == 1:
            allow_value = String(origins[0])
        else:
            allow_value = origin

    resp.headers.set("Access-Control-Allow-Origin", allow_value)
    resp.headers.append("Vary", "Origin")

    var exposed = config["exposed_headers"]
    if Python.int(Python.evaluate("len")(exposed)) > 0:
        resp.headers.set(
            "Access-Control-Expose-Headers",
            _join_parts(exposed, ", "),
        )


def _json_empty(status: Int) raises -> Response:
    """Return a minimal JSON response with given status."""
    var resp = Response(status=status)
    resp.body = List[UInt8]()
    resp.headers.set("Content-Type", "application/json")
    resp.headers.set("Content-Length", "0")
    return resp^


def _req_header(req: NovaRequest, name: String) raises -> String:
    """Read a request header — workaround for the preflight path where
    req may already be consumed. Called from _handle_preflight with
    the original req reference."""
    return ""  # placeholder; actual header reading is in _cors_fn


# Fix: _handle_preflight needs the actual req. We inline the
# request-header reading in _cors_fn before calling into helpers.
# This is handled by capturing origin/method before pipeline.next().


# ── CORSMiddleware struct ────────────────────────────────────────────────────

struct CORSMiddleware(Movable, Copyable):
    """Configurable CORS middleware for Nova.

    Wraps a ``CorsConfig`` and provides an ``install()`` method that
    returns a ``MiddlewareHandler`` ready for ``Nova.add_middleware()``.

    Usage::

        var cors = CORSMiddleware.permissive()
        app.add_middleware(cors.install()^)

        # Or with custom config:
        var cfg = CorsConfig()
        cfg.allowed_origins.append("https://example.com")
        cfg.allow_credentials = True
        var cors2 = CORSMiddleware(cfg)
        app.add_middleware(cors2.install()^)
    """

    var config: CorsConfig

    def __init__(out self):
        self.config = CorsConfig()

    def __init__(out self, var config: CorsConfig):
        self.config = config^

    @staticmethod
    def permissive() -> CORSMiddleware:
        """Factory for a wildcard-everything CORS middleware."""
        return CORSMiddleware(CorsConfig.permissive())

    def install(mut self) raises -> MiddlewareHandler:
        """Store config in sys module and return a ``MiddlewareHandler``.

        Must be called once per middleware instance, before the server
        starts accepting requests.
        """
        var key = "cors_" + String(_next_id())
        _mw_config_store(key, _config_to_py(self.config))
        return MiddlewareHandler(_cors_fn, key)
