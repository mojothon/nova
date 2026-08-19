"""Security headers middleware (Helmet-like).

Adds essential HTTP security headers to every response.  Headers
include CSP (Content-Security-Policy), HSTS, X-Frame-Options,
X-Content-Type-Options, Referrer-Policy, and Permissions-Policy.

Usage::

    from nova.security.headers import SecurityHeadersMiddleware

    var sh = SecurityHeadersMiddleware()
    app.add_middleware(sh.install()^)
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


# ── SecurityHeadersConfig ──────────────────────────────────────────────


struct SecurityHeadersConfig(Movable, Copyable):
    """Configuration for ``SecurityHeadersMiddleware``."""

    var content_security_policy: String
    var hsts_max_age: Int              # 0 = disable HSTS
    var x_frame_options: String        # DENY / SAMEORIGIN
    var x_content_type_options: String # nosniff
    var referrer_policy: String
    var permissions_policy: String
    var cross_origin_embedder_policy: String
    var cross_origin_opener_policy: String
    var cross_origin_resource_policy: String

    def __init__(out self) raises:
        # Sensible defaults: strict CSP off (opt-in), strict framing
        self.content_security_policy = ""
        self.hsts_max_age = 0
        self.x_frame_options = "DENY"
        self.x_content_type_options = "nosniff"
        self.referrer_policy = "strict-origin-when-cross-origin"
        self.permissions_policy = (
            "accelerometer=(), camera=(), geolocation=(), "
            "microphone=(), payment=()"
        )
        self.cross_origin_embedder_policy = "require-corp"
        self.cross_origin_opener_policy = "same-origin"
        self.cross_origin_resource_policy = "same-origin"

    @staticmethod
    def permissive() raises -> Self:
        """Dev-friendly config — relaxed framing, no HSTS."""
        var c = Self()
        c.x_frame_options = "SAMEORIGIN"
        c.cross_origin_embedder_policy = "unsafe-none"
        c.cross_origin_opener_policy = "unsafe-none"
        c.cross_origin_resource_policy = "cross-origin"
        return c^

    @staticmethod
    def production(hsts_max_age_sec: Int = 31536000) raises -> Self:
        """Production-grade config with HSTS."""
        var c = Self()
        c.hsts_max_age = hsts_max_age_sec
        return c^


# ── Helper: config → Python dict ───────────────────────────────────────


def _sh_config_to_py(config: SecurityHeadersConfig) raises -> PythonObject:
    var d = Python.dict()
    var _set = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")

    _ = _set(d, PythonObject("csp"), PythonObject(config.content_security_policy))
    _ = _set(d, PythonObject("hsts_max_age"), PythonObject(config.hsts_max_age))
    _ = _set(d, PythonObject("xfo"), PythonObject(config.x_frame_options))
    _ = _set(d, PythonObject("xcto"), PythonObject(config.x_content_type_options))
    _ = _set(d, PythonObject("rp"), PythonObject(config.referrer_policy))
    _ = _set(d, PythonObject("pp"), PythonObject(config.permissions_policy))
    _ = _set(d, PythonObject("coep"),
             PythonObject(config.cross_origin_embedder_policy))
    _ = _set(d, PythonObject("coop"),
             PythonObject(config.cross_origin_opener_policy))
    _ = _set(d, PythonObject("corp"),
             PythonObject(config.cross_origin_resource_policy))

    return d


# ── Helpers ────────────────────────────────────────────────────────────


def _add_header(mut resp: Response, name: String, value: String) raises:
    resp.headers.set(name, value)


# ── Middleware function ────────────────────────────────────────────────


def _sec_headers_fn(
    var req: NovaRequest, pipeline: Pipeline,
) raises -> Response:
    """Security headers middleware — stamps headers on every response."""
    var config = _mw_config_get("sec_headers")

    var resp = pipeline.next(req^)

    # Stash config field reads into local copies to avoid repeat dict lookups
    var csp = String(config.get("csp", PythonObject("")))
    var hsts = Int(py=Python.evaluate("lambda v: int(v)")(
        config.get("hsts_max_age", PythonObject(0)),
    ))
    var xfo = String(config.get("xfo", PythonObject("")))
    var xcto = String(config.get("xcto", PythonObject("")))
    var rp = String(config.get("rp", PythonObject("")))
    var pp = String(config.get("pp", PythonObject("")))
    var coep = String(config.get("coep", PythonObject("")))
    var coop = String(config.get("coop", PythonObject("")))
    var corp = String(config.get("corp", PythonObject("")))

    if csp != "":
        _add_header(resp, "Content-Security-Policy", csp)
    if hsts > 0:
        var hsts_val = "max-age=" + _int_str(hsts) + "; includeSubDomains"
        _add_header(resp, "Strict-Transport-Security", hsts_val)
    if xfo != "":
        _add_header(resp, "X-Frame-Options", xfo)
    if xcto != "":
        _add_header(resp, "X-Content-Type-Options", xcto)
    if rp != "":
        _add_header(resp, "Referrer-Policy", rp)
    if pp != "":
        _add_header(resp, "Permissions-Policy", pp)
    if coep != "":
        _add_header(resp, "Cross-Origin-Embedder-Policy", coep)
    if coop != "":
        _add_header(resp, "Cross-Origin-Opener-Policy", coop)
    if corp != "":
        _add_header(resp, "Cross-Origin-Resource-Policy", corp)

    return resp^


def _int_str(value: Int) raises -> String:
    """Convert Int to String via Python str()."""
    return String(Python.evaluate("lambda v: str(v)")(PythonObject(value)))


# ── SecurityHeadersMiddleware Builder ──────────────────────────────────


struct SecurityHeadersMiddleware(Movable):
    """Security headers middleware builder.

    Quick start::

        var sh = SecurityHeadersMiddleware.production()
        app.add_middleware(sh.install()^)
    """

    var _config: SecurityHeadersConfig

    def __init__(out self) raises:
        self._config = SecurityHeadersConfig()

    def __init__(out self, config: SecurityHeadersConfig) raises:
        self._config = config.copy()

    @staticmethod
    def production(hsts_sec: Int = 31536000) raises -> Self:
        var cfg = SecurityHeadersConfig.production(hsts_sec)
        return Self(cfg)

    @staticmethod
    def permissive() raises -> Self:
        var cfg = SecurityHeadersConfig.permissive()
        return Self(cfg)

    def install(self) raises -> MiddlewareHandler:
        var py_config = _sh_config_to_py(self._config)
        _mw_config_store("sec_headers", py_config)

        return MiddlewareHandler(_sec_headers_fn)
