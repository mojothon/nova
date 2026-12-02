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

from nova.core.request import NovaRequest
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.http.responses import json
from nova.middlewares.configs import CorsConfig, middleware_config_cors


# ── CorsConfig ───────────────────────────────────────────────────────────────

# ``CorsConfig`` lives in ``nova.middlewares.configs`` so that
# ``nova.middlewares.pipeline`` can reference every middleware's config type
# without importing the middleware itself. Re-exported here so
# ``from nova.middlewares.cors import CorsConfig`` keeps working.



# ── Helpers ──────────────────────────────────────────────────────────────────

def _origin_allowed(origin: String, config: CorsConfig) -> Bool:
    """Check if *origin* is in config's ``allowed_origins`` list.

    Wildcard ``*`` still refuses credentialed requests: the Fetch standard
    forbids answering those with ``*``, so the caller must fall back to an
    exact echo. That is why the wildcard branch is not simply "allow".
    """
    if origin.byte_length() == 0:
        return False
    for i in range(len(config.allowed_origins)):
        var entry = config.allowed_origins[i]
        if entry == "*":
            return not config.allow_credentials
        if entry == origin:
            return True
    return False


def _join_parts(parts: List[String], sep: String) -> String:
    """Join a list of strings with *sep*."""
    var out = ""
    for i in range(len(parts)):
        if i > 0:
            out += sep
        out += parts[i]
    return out^



# ── Middleware function ──────────────────────────────────────────────────────

def _cors_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """CORS middleware function — reads its own instance's config."""
    var config = pipeline.cfg().value()[].cors.copy()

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
    origin: String, acrh: String, config: CorsConfig
) raises -> Response:
    """Build a 204 preflight response with full CORS headers."""
    var resp = _json_empty(204)

    _stamp_cors_headers(resp, origin, config)

    # Allow-Methods
    resp.headers.set(
        "Access-Control-Allow-Methods",
        _join_parts(config.allowed_methods, ", "),
    )

    # Allow-Headers: echo what the request asked for when the operator did
    # not pin a list.
    if len(config.allowed_headers) == 0:
        if acrh != "":
            resp.headers.set("Access-Control-Allow-Headers", acrh)
    else:
        resp.headers.set(
            "Access-Control-Allow-Headers",
            _join_parts(config.allowed_headers, ", "),
        )

    # Max-Age
    resp.headers.set(
        "Access-Control-Max-Age",
        String(config.max_age),
    )

    return resp^


def _stamp_cors_headers(
    mut resp: Response, origin: String, config: CorsConfig
) raises:
    """Attach CORS response headers to *resp*."""
    var allow_value: String

    if config.allow_credentials:
        allow_value = origin
        resp.headers.set("Access-Control-Allow-Credentials", "true")
    else:
        if len(config.allowed_origins) == 1 and config.allowed_origins[0] == "*":
            allow_value = "*"
        elif len(config.allowed_origins) == 1:
            allow_value = config.allowed_origins[0]
        else:
            allow_value = origin

    resp.headers.set("Access-Control-Allow-Origin", allow_value)
    resp.headers.append("Vary", "Origin")

    if len(config.exposed_headers) > 0:
        resp.headers.set(
            "Access-Control-Expose-Headers",
            _join_parts(config.exposed_headers, ", "),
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
        """Return a ``MiddlewareHandler`` carrying this instance's config.

        Call once per instance, before the server accepts requests. The config
        travels with the handler, so two installs with different origins have
        nothing shared for one to overwrite the other in.
        """
        return MiddlewareHandler(
            _cors_fn,
            middleware_config_cors(self.config.copy()),
            python_free=True,
        )
