"""Middleware configuration values, defined apart from the middleware code.

Why this file exists
--------------------

Middleware have no closure to capture their configuration in — Mojo 1.0
resolves an ``install()``-style registration to a bare function pointer, so
the configuration has to travel *beside* the handler that reads it.

For a long time that meant serializing it into ``sys._nova_mw_configs`` (a
Python dict) on install and reading it back per request, which put an
``import_module("sys")`` plus several ``Python.evaluate`` round-trips on every
request — and made the request path unusable from threads that may not call
into Python at all.

The configuration values themselves were always Mojo structs. This module
collects those structs in one place so the carrier can reference them without
importing the middleware that owns them: ``nova.core.middleware`` depends on
this file, not the reverse. Nothing here imports Nova — keep it that way, or
the import graph gains a cycle.
"""

from std.collections import List


# ── Kinds ───────────────────────────────────────────────────────────────────
# A ``MiddlewareConfig`` is a tagged aggregation rather than a union type:
# every middleware reads its own field under its own kind, and a mismatch is
# a bug caught by construction, not by casting.

comptime MW_NONE = 0
comptime MW_CORS = 1
comptime MW_REQUEST_ID = 2


# ── RequestID ───────────────────────────────────────────────────────────────


struct RequestIDConfig(Movable, Copyable):
    """Configuration for :class:`RequestIDMiddleware`."""

    var header_name: String
    var generate_id: Bool
    var prefix: String

    def __init__(out self):
        self.header_name = "X-Request-ID"
        self.generate_id = True
        self.prefix = "req-"

    def __init__(
        out self,
        header_name: String,
        generate_id: Bool,
        prefix: String,
    ):
        self.header_name = header_name
        self.generate_id = generate_id
        self.prefix = prefix


# ── CORS ────────────────────────────────────────────────────────────────────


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


# ── Carrier ─────────────────────────────────────────────────────────────────


struct MiddlewareConfig(Movable, Copyable):
    """One middleware instance's configuration, owned by its handler.

    Not a union: each field is its own concrete struct, and ``kind`` says
    which one is populated. Every field is cheap to default-construct because
    an unpopulated one is empty, never garbage — reading another middleware's
    field yields defaults rather than a crash, which is why it is fine to
    carry all of them in one value.

    Add a field here when adding middleware that needs per-instance state,
    and bump ``MW_*`` by one.
    """

    var kind: Int
    var cors: CorsConfig
    var request_id: RequestIDConfig

    def __init__(out self):
        self.kind = MW_NONE
        self.cors = CorsConfig()
        self.request_id = RequestIDConfig()


def middleware_config_none() -> MiddlewareConfig:
    """Empty configuration for middleware that carries none."""
    return MiddlewareConfig()


def middleware_config_cors(var config: CorsConfig) -> MiddlewareConfig:
    """Wrap a CORS config in the shared carrier."""
    var cfg = MiddlewareConfig()
    cfg.kind = MW_CORS
    cfg.cors = config^
    return cfg^


def middleware_config_request_id(
    var config: RequestIDConfig,
) -> MiddlewareConfig:
    """Wrap a request-id config in the shared carrier."""
    var cfg = MiddlewareConfig()
    cfg.kind = MW_REQUEST_ID
    cfg.request_id = config^
    return cfg^
