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

from nova.http import Response
from std.collections import List

from nova.core.rand import random_hex
from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.http.responses import json
from nova.middlewares.configs import CsrfConfig, middleware_config_csrf


# ``CsrfConfig`` lives in ``nova.middlewares.configs`` and is imported
# above, so callers looking for it here still find it.


# ── Helper: generate random token ──────────────────────────────────────


def _generate_token(n_bytes: Int) raises -> String:
    """Generate a cryptographically random hex token.

    Native: draws from the OS CSPRNG via
    :func:`nova.core.rand.random_hex` — no Python round-trip.
    """
    return random_hex(n_bytes)


# ── Helper: config → Python dict ───────────────────────────────────────


# ── Middleware function ────────────────────────────────────────────────


def _csrf_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """CSRF middleware function."""
    var config = pipeline.cfg().value()[].csrf.copy()

    # Check if path is exempt
    for i in range(len(config.exempt_paths)):
        # req.url is the full URL; extract path after first '?' for comparison
        var req_path = req.url
        var qmark = req_path.find("?")
        if qmark != -1:
            var path_only = String(req_path[byte=0:qmark])
            req_path = path_only^
        if config.exempt_paths[i] == req_path:
            return pipeline.next(req^)

    # Safe methods skip CSRF check
    for i in range(len(config.safe_methods)):
        if config.safe_methods[i] == req.method:
            return pipeline.next(req^)

    # Extract token from cookie and header
    var cookie_name = config.cookie_name
    var header_name = config.header_name

    var cookie_token = req.cookie(cookie_name)
    var header_token = req.header(header_name)

    if cookie_token != "" and cookie_token == header_token:
        return pipeline.next(req^)

    # Static JSON body — no need for a serializer round-trip.
    return json('{"error":"CSRF token missing or invalid"}', status=403)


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
        """Return a ``MiddlewareHandler`` carrying this instance's config.

        Used to store under the constant key ``"csrf"``: two apps with
        different exempt paths in one process agreed on whichever installed
        last. The config now travels with the handler being installed.
        """
        return MiddlewareHandler(
            _csrf_fn, "", middleware_config_csrf(self._config.copy())
        )
