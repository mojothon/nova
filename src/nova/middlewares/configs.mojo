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
importing the middleware that owns them: ``nova.middlewares.pipeline`` depends on
this file, not the reverse. Nothing here imports Nova — keep it that way, or
the import graph gains a cycle.
"""

from std.collections import List, Optional
from std.memory import Pointer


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
comptime MW_SESSION = 10
comptime MW_CACHE = 11
comptime MW_I18N = 12
comptime MW_METRICS = 13
comptime MW_TRACE = 14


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

    ``cell_addr`` is the address of the atomic cells the limiter ticks.
    It is allocated at install time and deliberately leaked (see
    ``_alloc_cell`` in the middleware): middleware structs are copyable and
    every copy shares the address, so freeing any of them would free it for
    all. Carrying it here means two instances ticking two buckets can no
    longer disagree about which bucket is theirs.

    ``per_client`` is the opt-in switch for one bucket per client
    address instead of one bucket for everything.  Header-keyed buckets
    are deliberately not on offer: middleware sees the headers
    ``NovaRequest`` carries, and that is a fixed list (see
    ``nova.core.request``), so a header nobody grabbed would silently
    put every client in the same bucket.
    """

    var rate: Int
    var burst: Int
    var status_code: Int
    var message: String
    var per_client: Bool
    var cell_addr: Int

    def __init__(out self):
        self.rate = 100
        self.burst = 20
        self.status_code = 429
        self.message = '{"error":"Too Many Requests"}'
        self.per_client = False
        self.cell_addr = 0

    def __init__(
        out self,
        rate: Int,
        burst: Int,
        status_code: Int,
        message: String,
        per_client: Bool,
        cell_addr: Int,
    ):
        self.rate = rate
        self.burst = burst
        self.status_code = status_code
        self.message = message
        self.per_client = per_client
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

comptime DEFAULT_CSP = "default-src 'self'; object-src 'none'; base-uri 'self'; frame-ancestors 'self'"
"""The CSP ``production()`` ships unless you say otherwise (since 2.0).

``default-src 'self'`` is what makes it worth sending: it covers
``script-src``, so inline scripts and CDN resources stop working until
they are allowed back. The other three close holes that no application
depends on — plugins (``object-src 'none'``), ``<base>`` hijacking
(``base-uri``) and framing (``frame-ancestors``). A stricter policy is
always a per-application decision; this is the strictest one that is
not.
"""


struct SecurityHeadersConfig(Movable, Copyable):
    """Configuration for ``SecurityHeadersMiddleware``.

    Note the constructors are not ``raises``: the carrier
    (``MiddlewareConfig``) default-constructs every member, and a ``raises``
    here would force that exemption up through the pipeline construction and
    into every call site. Nothing being assigned can fail, so it is simply
    honest to drop it.
    """

    var content_security_policy: String
    """Empty means "send no CSP at all" — see :meth:`production`."""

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
    def production(
        hsts_max_age_sec: Int = 31536000, csp: String = DEFAULT_CSP
    ) -> Self:
        """Production-grade config: HSTS *and* a Content-Security-Policy.

        Since 2.0 a CSP ships by default — :data:`DEFAULT_CSP`, the
        strictest policy that is still application-agnostic. It is the
        one header that blunts XSS, and an empty one blunts nothing;
        the reason it used to be opt-in is that it *can* break a page
        that already works: inline ``<script>`` / ``<style>`` and any
        resource from a CDN are blocked until you allow them.  Both
        exits stay open:

        - pass your own ``csp`` to replace the default wholesale;
        - pass ``csp=""`` to ship no CSP at all (1.x behaviour).

        HSTS has been on by default for longer and still is: it cannot
        break a page that already works over HTTPS.
        """
        var c = Self()
        c.hsts_max_age = hsts_max_age_sec
        c.content_security_policy = csp
        return c^


# ── CSRF ────────────────────────────────────────────────────────────────────


struct CsrfConfig(Movable, Copyable):
    """Configuration for ``CsrfMiddleware``."""

    var cookie_name: String
    var header_name: String
    var token_bytes: Int
    var safe_methods: List[String]
    var exempt_paths: List[String]
    var constant_time: Bool
    """Compare the cookie and header tokens in constant time.

    On by default since 2.0. Plain ``==`` takes a time that depends on
    where the first differing byte is, so a caller able to time the
    response can recover the token a byte at a time; the constant-time
    path folds every byte into an accumulator and reads the answer once.
    Set it to ``False`` to get the old comparison back — the two agree
    on every input, so this is purely about what the timing says.
    """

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
        self.constant_time = True


# ── Session ─────────────────────────────────────────────────────────────────


struct SessionConfig(Movable, Copyable):
    """Configuration for ``SessionMiddleware``.

    ``secret`` signs the session cookie; ``install()`` refuses an empty one
    before this value ever reaches the request path.
    """

    var cookie_name: String
    var secret: String
    var max_age: Int
    var secure: Bool
    var http_only: Bool
    var same_site: String
    var backend: String
    var redis: String
    var mem: Optional[Pointer[UInt8, MutUntrackedOrigin]]
    """Opaque handle to *this install's* memory store.

    The store is state, not configuration: ``SessionMiddleware.install``
    allocates one cell per install and carries the address here so the
    request path can reach it.  It is typed as raw bytes because this
    file must not import nova (see the header) —
    :class:`nova.session.store.SessionMemory` reinterpreted it, and empty
    means "no store was installed".
    """

    def __init__(out self):
        self.cookie_name = "sid"
        self.secret = ""
        self.max_age = 604800
        self.secure = True
        self.http_only = True
        # Same value as flare's ``SameSite.LAX``. Not imported here
        # on purpose: this file must not depend on nova (see header).
        self.same_site = "Lax"
        self.backend = "memory"
        self.redis = "127.0.0.1:6379"
        self.mem = Optional[Pointer[UInt8, MutUntrackedOrigin]]()

    def __init__(
        out self,
        cookie_name: String,
        secret: String,
        max_age: Int,
        secure: Bool,
        http_only: Bool,
        same_site: String,
        backend: String,
        redis: String,
    ):
        self.cookie_name = cookie_name
        self.secret = secret
        self.max_age = max_age
        self.secure = secure
        self.http_only = http_only
        self.same_site = same_site
        self.backend = backend
        self.redis = redis
        self.mem = Optional[Pointer[UInt8, MutUntrackedOrigin]]()


# ── Response cache ──────────────────────────────────────────────────────────


struct CacheConfig(Movable, Copyable):
    """Configuration for ``CacheMiddleware``.

    Constructors here are not ``raises`` even though callers treat some as
    expensive: nothing assigned can fail, and this struct now sits inside
    ``MiddlewareConfig``, whose default construction would otherwise have to
    propagate ``raises`` through the whole pipeline.
    """

    var ttl_seconds: Float64
    """Default TTL for cached entries."""

    var max_entries: Int
    """Max cache entries (LRU eviction)."""

    var cacheable_methods: List[String]
    var cacheable_statuses: List[Int]
    var etag_algorithm: String
    """Which digest the cache ETag is built from.

    - ``"sha256"`` (default) — 64 hex chars, safest.
    - ``"md5"`` — 32 hex chars.  Fine as an ETag (a cache validator, not
      a security primitive) but MD5 is broken as a hash.
    - ``"body_hash"`` — 16 hex chars of FNV-1a 64; non-cryptographic and
      much faster, for large bodies on a trusted cache path.

    Any other value raises when the ETag is generated rather than
    silently falling back — a cache that quietly changed validators
    would serve stale bodies.
    """

    var exclude_paths: List[String]
    var vary_headers: List[String]
    var backend: String
    """``"memory"`` (default) / ``"redis"``."""

    var share_authenticated: Bool
    """Cache responses to requests that carry credentials.

    Default False: a request with an ``Authorization`` or ``Cookie``
    header is neither served from nor stored in the cache.  There is no
    safe default key for such a request — the credential is not part of
    the key, so the first caller's body would be handed to the next.
    """

    var redis_host: String
    var redis_port: Int
    var redis_key_prefix: String

    def __init__(out self):
        self.ttl_seconds = 60.0
        self.max_entries = 1000
        self.cacheable_methods = List[String]()
        self.cacheable_methods.append("GET")
        self.cacheable_statuses = List[Int]()
        self.cacheable_statuses.append(200)
        self.etag_algorithm = "sha256"
        self.exclude_paths = List[String]()
        self.vary_headers = List[String]()
        self.backend = "memory"
        self.share_authenticated = False
        self.redis_host = "127.0.0.1"
        self.redis_port = 6379
        self.redis_key_prefix = "nova:cache:"

    @staticmethod
    def permissive(ttl_sec: Float64 = 60.0) -> Self:
        var c = Self()
        c.ttl_seconds = ttl_sec
        return c^

    @staticmethod
    def production(ttl_sec: Float64 = 30.0, max_entries: Int = 5000) -> Self:
        var c = Self()
        c.ttl_seconds = ttl_sec
        c.max_entries = max_entries
        c.cacheable_statuses = List[Int]()
        c.cacheable_statuses.append(200)
        c.cacheable_statuses.append(304)
        return c^

    @staticmethod
    def redis(
        host: String = "127.0.0.1",
        port: Int = 6379,
        key_prefix: String = "nova:cache:",
        ttl_sec: Float64 = 60.0,
    ) -> Self:
        """Preset backed by a shared Redis server (cluster-wide cache)."""
        var c = Self()
        c.ttl_seconds = ttl_sec
        c.backend = "redis"
        c.redis_host = host
        c.redis_port = port
        c.redis_key_prefix = key_prefix
        return c^


# ── i18n (request-path half only) ───────────────────────────────────────────


struct I18nConfig(Movable, Copyable):
    """The part of an i18n mount the request path reads.

    Deliberately does **not** include the translation catalog: that stays on
    ``sys`` as process-wide state, so an i18n mount is still effectively
    single-instance per process. This struct carries what no longer needs to
    be shared, which removes the per-request Python read.
    """

    var cookie_name: String
    var query_param: String

    def __init__(out self):
        self.cookie_name = "lang"
        self.query_param = "lang"

    def __init__(out self, cookie_name: String, query_param: String):
        self.cookie_name = cookie_name
        self.query_param = query_param


# ── Metrics ─────────────────────────────────────────────────────────────────


struct MetricsConfig(Movable, Copyable):
    """Request-path half of ``MetricsMiddleware``.

    ``exclude_path`` is configuration; ``reg`` is how the request reaches the
    registry without going through Python.  Metrics are accumulated state
    shared by the whole process, so there is one registry per process — but
    the *address* of it is what travels here, threaded through the handler
    instead of through ``sys`` the way the entries used to be.

    Raw bytes because this file must not import nova
    (see :attr:`SessionConfig.mem`): :mod:`nova.observability.registry`
    reinterprets it, and empty means "no registry was installed".
    """

    var exclude_path: String
    var reg: Optional[Pointer[UInt8, MutUntrackedOrigin]]

    def __init__(out self):
        self.exclude_path = "/metrics"
        self.reg = Optional[Pointer[UInt8, MutUntrackedOrigin]]()

    def __init__(out self, exclude_path: String):
        self.exclude_path = exclude_path
        self.reg = Optional[Pointer[UInt8, MutUntrackedOrigin]]()


# ── Trace ───────────────────────────────────────────────────────────────────


struct TraceConfig(Movable, Copyable):
    """Request-path configuration of ``TraceMiddleware``.

    Carries the sampler **flattened** into its ``kind`` / ``ratio`` rather than
    a ``TraceSampler``: this file cannot depend on ``nova.observability``, so
    the middleware rebuilds the sampler on the other side.
    """

    var service_name: String
    var exclude_path: String
    var sampler_kind: String
    var sampler_ratio: Float64

    def __init__(out self):
        self.service_name = "nova"
        self.exclude_path = ""
        self.sampler_kind = "always"
        self.sampler_ratio = 1.0

    def __init__(
        out self,
        service_name: String,
        exclude_path: String,
        sampler_kind: String,
        sampler_ratio: Float64,
    ):
        self.service_name = service_name
        self.exclude_path = exclude_path
        self.sampler_kind = sampler_kind
        self.sampler_ratio = sampler_ratio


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
    var session: SessionConfig
    var cache: CacheConfig
    var i18n: I18nConfig
    var metrics: MetricsConfig
    var trace: TraceConfig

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
        self.session = SessionConfig()
        self.cache = CacheConfig()
        self.i18n = I18nConfig()
        self.metrics = MetricsConfig()
        self.trace = TraceConfig()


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


def middleware_config_session(var config: SessionConfig) -> MiddlewareConfig:
    """Wrap a session config in the shared carrier."""
    var cfg = MiddlewareConfig()
    cfg.kind = MW_SESSION
    cfg.session = config^
    return cfg^


def middleware_config_cache(var config: CacheConfig) -> MiddlewareConfig:
    """Wrap a cache config in the shared carrier."""
    var cfg = MiddlewareConfig()
    cfg.kind = MW_CACHE
    cfg.cache = config^
    return cfg^


def middleware_config_i18n(var config: I18nConfig) -> MiddlewareConfig:
    """Wrap an i18n config in the shared carrier."""
    var cfg = MiddlewareConfig()
    cfg.kind = MW_I18N
    cfg.i18n = config^
    return cfg^


def middleware_config_metrics(var config: MetricsConfig) -> MiddlewareConfig:
    """Wrap a metrics config in the shared carrier."""
    var cfg = MiddlewareConfig()
    cfg.kind = MW_METRICS
    cfg.metrics = config^
    return cfg^


def middleware_config_trace(var config: TraceConfig) -> MiddlewareConfig:
    """Wrap a trace config in the shared carrier."""
    var cfg = MiddlewareConfig()
    cfg.kind = MW_TRACE
    cfg.trace = config^
    return cfg^
