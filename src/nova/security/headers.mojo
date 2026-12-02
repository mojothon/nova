"""Security headers middleware (Helmet-like).

Adds essential HTTP security headers to every response.  Headers
include CSP (Content-Security-Policy), HSTS, X-Frame-Options,
X-Content-Type-Options, Referrer-Policy, and Permissions-Policy.

Usage::

    from nova.security.headers import SecurityHeadersMiddleware

    var sh = SecurityHeadersMiddleware()
    app.add_middleware(sh.install()^)
"""

from nova.http import Response
from std.collections import List

from nova.core.request import NovaRequest
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.http.responses import json
from nova.middlewares.configs import (
    SecurityHeadersConfig,
    middleware_config_security_headers,
)


# ``SecurityHeadersConfig`` lives in ``nova.middlewares.configs`` so that
# ``nova.middlewares.pipeline`` can reference it without importing this module.
# Imported above, which re-exports it for callers who look for it here.


# ── Helpers ────────────────────────────────────────────────────────────


def _add_header(mut resp: Response, name: String, value: String) raises:
    resp.headers.set(name, value)


# ── Middleware function ────────────────────────────────────────────────


def _sec_headers_fn(
    var req: NovaRequest, pipeline: Pipeline,
) raises -> Response:
    """Security headers middleware — stamps headers on every response."""
    # The config must be taken on the way *in*: the pipeline tracks a cursor,
    # not a call stack, so after ``next()`` ``cfg()`` answers with the *next*
    # middleware's config (see ``Pipeline.cfg``) — which here means the default
    # one, i.e. an empty CSP and no headers stamped at all.
    var config = pipeline.cfg().value()[].security_headers.copy()
    var resp = pipeline.next(req^)
    var csp = config.content_security_policy
    var hsts = config.hsts_max_age
    var xfo = config.x_frame_options
    var xcto = config.x_content_type_options
    var rp = config.referrer_policy
    var pp = config.permissions_policy
    var coep = config.cross_origin_embedder_policy
    var coop = config.cross_origin_opener_policy
    var corp = config.cross_origin_resource_policy

    if csp != "":
        _add_header(resp, "Content-Security-Policy", csp)
    if hsts > 0:
        var hsts_val = "max-age=" + String(hsts) + "; includeSubDomains"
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
        """Return a ``MiddlewareHandler`` carrying this instance's config.

        Previously this stored under the *constant* key ``"sec_headers"``, so a
        second install anywhere in the process silently retuned the first. The
        config now travels with the handler being installed.
        """
        return MiddlewareHandler(
            _sec_headers_fn, middleware_config_security_headers(self._config.copy()),
        )
