"""LoggerMiddleware — structured request logging for Nova.

Logs every request with method, URL, status code, and latency.
Configurable log level, prefix, and output destination.

Usage::

    var logger = LoggerMiddleware()
    app.add_middleware(logger.install()^)

    # Custom config:
    var logger = LoggerMiddleware(prefix="[myapp]", log_level=LOG_LEVEL_DEBUG)
    app.add_middleware(logger.install()^)

At DEBUG each request also gets a ``HDR`` line listing its headers. Those
go through :func:`nova.security.redact.redact_header_summary` first, so
credentials render as ``[secret, N bytes]``: turning debug logging on is
not supposed to mean rotating every token in the system afterwards.
"""

from nova.http import Response
from std.time import perf_counter_ns

from nova.core.request import NovaRequest
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from std.sys import stderr
from nova.middlewares.configs import LoggerConfig, middleware_config_logger
from nova.security.redact import redact_header_summary


# ── Log level constants ──────────────────────────────────────────────────────

comptime LOG_LEVEL_DEBUG = 0
comptime LOG_LEVEL_INFO = 1
comptime LOG_LEVEL_WARN = 2
comptime LOG_LEVEL_ERROR = 3


# ── LoggerMiddleware ─────────────────────────────────────────────────────────

struct LoggerMiddleware(Movable, Copyable):
    """Structured request-logging middleware.

    Fields:
        prefix: Prepended to every log line (default ``"[nova]"``).
        log_level: Minimum level to emit (default ``LOG_LEVEL_INFO``).
    """

    var prefix: String
    var log_level: Int

    def __init__(out self):
        self.prefix = "[nova]"
        self.log_level = LOG_LEVEL_INFO

    def __init__(out self, prefix: String, log_level: Int):
        self.prefix = prefix
        self.log_level = log_level

    def install(mut self) raises -> MiddlewareHandler:
        """Return a ``MiddlewareHandler`` carrying this instance's config."""
        var config = LoggerConfig(self.prefix, self.log_level)
        return MiddlewareHandler(
            _logger_fn,
            middleware_config_logger(config^),
            python_free=True,
        )

    @staticmethod
    def development() -> LoggerMiddleware:
        """Factory: DEBUG level with ``[nova-dev]`` prefix."""
        return LoggerMiddleware("[nova-dev]", LOG_LEVEL_DEBUG)


# ── Emission decisions ────────────────────────────────────────────────────────

def _hdr_line_wanted(log_level: Int) -> Bool:
    """The redacted HDR line is a DEBUG-only diagnostic.

    Extracted so the exact-DEBUG boundary is unit-testable without
    capturing native stderr — the middleware emits this line only
    when the level sits at (or below) DEBUG.
    """
    if log_level <= LOG_LEVEL_DEBUG:
        return True
    return False


def _out_line_wanted(status: Int, log_level: Int) -> Bool:
    """The OUT line: every 4xx/5xx always, 2xx/3xx at INFO and below.

    The 5xx and 4xx bands emit identical text today — they exist as
    separate branches so they can diverge later without touching the
    level gate. Extracted for the same testability reason as
    ``_hdr_line_wanted``; the exact 400 and INFO boundaries were
    previously invisible to any test.
    """
    if status >= 500:
        return True
    if status >= 400:
        return True
    if log_level <= LOG_LEVEL_INFO:
        return True
    return False



# ── Middleware function ───────────────────────────────────────────────────────

def _logger_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Log method, url, status, and latency around the inner handler."""
    var config = pipeline.cfg().value()[].logger.copy()
    var prefix = config.prefix
    var log_level = config.log_level

    var method = req.method
    var url = req.url
    var start_ns = perf_counter_ns()

    _stderr_line(prefix + " IN  " + method + " " + url + " from " + req.client_ip())

    # At DEBUG the headers are worth having (why did auth fail?) — redacted
    # first, because Authorization/Cookie land in exactly the same log file
    # everything else does, and one debug session should not mean rotating
    # every credential that went through it.
    if _hdr_line_wanted(log_level):
        _stderr_line(prefix + " HDR " + method + " " + url + " " + redact_header_summary(req.headers))

    var resp = pipeline.next(req^)

    var elapsed_us = Float64(perf_counter_ns() - start_ns) / 1000.0
    var status = resp.status

    if _out_line_wanted(status, log_level):
        _stderr_line(
            prefix + " OUT " + method + " " + url
            + " → " + String(status) + " (" + String(elapsed_us) + " μs)"
        )

    return resp^


def _stderr_line(msg: String) raises:
    """Write a line to stderr — native, unbuffered.

    This used to go through ``sys.stderr`` (plus a ``sys._nova_stderr``
    override slot nothing ever set), which meant an ``import_module`` on
    every log line — i.e. on every request that had the logger mounted.
    """
    print(msg, file=stderr)
