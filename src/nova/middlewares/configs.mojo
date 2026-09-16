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
comptime MW_LOGGER = 3
comptime MW_RECOVERY = 4
comptime MW_PROBLEM = 5
comptime MW_RATE_LIMIT = 6
comptime MW_COMPRESSION = 7
comptime MW_SECURITY_HEADERS = 8
comptime MW_CSRF = 9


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


# ── Logger ──────────────────────────────────────────────────────────────────


struct LoggerConfig(Movable, Copyable):
    """Configuration for ``LoggerMiddleware``.

    The level constants live beside the middleware (``LOG_LEVEL_*``) because
    they are part of its public surface; this struct holds the *values* the
    request path needs.
    """

    var prefix: String
    var log_level: Int

    def __init__(out self):
        self.prefix = "[nova]"
        self.log_level = 1  # LOG_LEVEL_INFO

    def __init__(out self, prefix: String, log_level: Int):
        self.prefix = prefix
        self.log_level = log_level


# ── Recovery ────────────────────────────────────────────────────────────────


struct RecoveryConfig(Movable, Copyable):
    """Configuration for ``RecoveryMiddleware``."""

    var include_detail: Bool
    var log_to_stderr: Bool

    def __init__(out self):
        self.include_detail = False
        self.log_to_stderr = True

    def __init__(out self, include_detail: Bool, log_to_stderr: Bool):
        self.include_detail = include_detail
        self.log_to_stderr = log_to_stderr


# ── Problem details ─────────────────────────────────────────────────────────


struct ProblemConfig(Movable, Copyable):
    """Configuration for ``ProblemDetailsMiddleware``."""

    var include_instance: Bool

    def __init__(out self):
        self.include_instance = True

    def __init__(out self, include_instance: Bool):
        self.include_instance = include_instance


# ── Rate limit ──────────────────────────────────────────────────────────────


struct RateLimitConfig(Movable, Copyable):
    """Configuration for ``RateLimitMiddleware``.

    ``cell_addr`` is the address of the atomic counter pair the limiter ticks.
    It is allocated at install time and deliberately leaked (see
    ``_alloc_cell`` in the middleware): middleware structs are copyable and
    every copy shares the address, so freeing any of them would free it for
    all. Carrying it here means two instances ticking two buckets can no
    longer disagree about which bucket is theirs.
    """

    var rate: Int
    var burst: Int
    var status_code: Int
    var message: String
    var cell_addr: Int

    def __init__(out self):
        self.rate = 100
        self.burst = 20
        self.status_code = 429
        self.message = '{"error":"Too Many Requests"}'
        self.cell_addr = 0

    def __init__(
        out self,
        rate: Int,
        burst: Int,
        status_code: Int,
        message: String,
        cell_addr: Int,
    ):
        self.rate = rate
        self.burst = burst
        self.status_code = status_code
        self.message = message
        self.cell_addr = cell_addr


# ── Compression ─────────────────────────────────────────────────────────────


struct CompressionConfig(Movable, Copyable):
    """Configuration for ``CompressionMiddleware``."""

    var min_size_bytes: Int
    var gzip_level: Int
    var brotli_quality: Int
    var enable_brotli: Bool
    var enable_gzip: Bool

    def __init__(out self):
        self.min_size_bytes = 1024
        self.gzip_level = 6
        self.brotli_quality = 5
        self.enable_brotli = True
        self.enable_gzip = True

    def __init__(
        out self,
        min_size_bytes: Int,
        gzip_level: Int,
        brotli_quality: Int,
        enable_brotli: Bool,
        enable_gzip: Bool,
    ):
        self.min_size_bytes = min_size_bytes
        self.gzip_level = gzip_level
        self.brotli_quality = brotli_quality
        self.enable_brotli = enable_brotli
        self.enable_gzip = enable_gzip


# ── Security headers ────────────────────────────────────────────────────────


struct SecurityHeadersConfig(Movable, Copyable):
    """Configuration for ``SecurityHeadersMiddleware``.

    Note the constructors are not ``raises``: the carrier
    (``MiddlewareConfig``) default-constructs every member, and a ``raises``
    here would force that exemption up through the pipeline construction and
    into every call site. Nothing being assigned can fail, so it is simply
    honest to drop it.
    """

    var content_security_policy: String
    var hsts_max_age: Int
    """Seconds. ``0`` disables ``Strict-Transport-Security``."""

    var x_frame_options: String
    var x_content_type_options: String
    var referrer_policy: String
    var permissions_policy: String
    var cross_origin_embedder_policy: String
    var cross_origin_opener_policy: String
    var cross_origin_resource_policy: String

    def __init__(out self):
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
    def permissive() -> Self:
        """Dev-friendly config — relaxed framing, no HSTS."""
        var c = Self()
        c.x_frame_options = "SAMEORIGIN"
        c.cross_origin_embedder_policy = "unsafe-none"
        c.cross_origin_opener_policy = "unsafe-none"
        c.cross_origin_resource_policy = "cross-origin"
        return c^

    @staticmethod
    def production(hsts_max_age_sec: Int = 31536000) -> Self:
        """Production-grade config with HSTS."""
        var c = Self()
        c.hsts_max_age = hsts_max_age_sec
        return c^


# ── CSRF ────────────────────────────────────────────────────────────────────


struct CsrfConfig(Movable, Copyable):
    """Configuration for ``CsrfMiddleware``."""

    var cookie_name: String
    var header_name: String
    var token_bytes: Int
    var safe_methods: List[String]
    var exempt_paths: List[String]

    def __init__(out self):
        self.cookie_name = "csrf_token"
        self.header_name = "X-CSRF-Token"
        self.token_bytes = 32
        self.safe_methods = List[String]()
        self.safe_methods.append("GET")
        self.safe_methods.append("HEAD")
        self.safe_methods.append("OPTIONS")
        self.safe_methods.append("TRACE")
        self.exempt_paths = List[String]()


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
    var logger: LoggerConfig
    var recovery: RecoveryConfig
    var problem: ProblemConfig
    var rate_limit: RateLimitConfig
    var compression: CompressionConfig
    var security_headers: SecurityHeadersConfig
    var csrf: CsrfConfig

    def __init__(out self):
        self.kind = MW_NONE
        self.cors = CorsConfig()
        self.request_id = RequestIDConfig()
        self.logger = LoggerConfig()
        self.recovery = RecoveryConfig()
        self.problem = ProblemConfig()
        self.rate_limit = RateLimitConfig()
        self.compression = CompressionConfig()
        self.security_headers = SecurityHeadersConfig()
        self.csrf = CsrfConfig()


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


def middleware_config_logger(var config: LoggerConfig) -> MiddlewareConfig:
    """Wrap a logger config in the shared carrier."""
    var cfg = MiddlewareConfig()
    cfg.kind = MW_LOGGER
    cfg.logger = config^
    return cfg^


def middleware_config_recovery(var config: RecoveryConfig) -> MiddlewareConfig:
    """Wrap a recovery config in the shared carrier."""
    var cfg = MiddlewareConfig()
    cfg.kind = MW_RECOVERY
    cfg.recovery = config^
    return cfg^


def middleware_config_problem(var config: ProblemConfig) -> MiddlewareConfig:
    """Wrap a problem-details config in the shared carrier."""
    var cfg = MiddlewareConfig()
    cfg.kind = MW_PROBLEM
    cfg.problem = config^
    return cfg^


def middleware_config_rate_limit(
    var config: RateLimitConfig,
) -> MiddlewareConfig:
    """Wrap a rate-limit config in the shared carrier."""
    var cfg = MiddlewareConfig()
    cfg.kind = MW_RATE_LIMIT
    cfg.rate_limit = config^
    return cfg^


def middleware_config_compression(
    var config: CompressionConfig,
) -> MiddlewareConfig:
    """Wrap a compression config in the shared carrier."""
    var cfg = MiddlewareConfig()
    cfg.kind = MW_COMPRESSION
    cfg.compression = config^
    return cfg^


def middleware_config_security_headers(
    var config: SecurityHeadersConfig,
) -> MiddlewareConfig:
    """Wrap a security-headers config in the shared carrier."""
    var cfg = MiddlewareConfig()
    cfg.kind = MW_SECURITY_HEADERS
    cfg.security_headers = config^
    return cfg^


def middleware_config_csrf(var config: CsrfConfig) -> MiddlewareConfig:
    """Wrap a CSRF config in the shared carrier."""
    var cfg = MiddlewareConfig()
    cfg.kind = MW_CSRF
    cfg.csrf = config^
    return cfg^
