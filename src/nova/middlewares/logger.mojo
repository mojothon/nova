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
from std.python import Python, PythonObject
from std.time import perf_counter_ns

from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.middlewares._config import _next_id, _mw_config_store, _mw_config_get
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
        """Store config and return a ``MiddlewareHandler``."""
        var config = Python.dict()
        var _set = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")
        _ = _set(config, PythonObject("prefix"), PythonObject(self.prefix))
        _ = _set(config, PythonObject("log_level"), Python.int(self.log_level))

        var key = "logger_" + String(_next_id())
        _mw_config_store(key, config)

        # Bind key into the function via a second sys attr
        var sys_mod = Python.import_module("sys")
        sys_mod._nova_mw_logger_key = PythonObject(key)

        return MiddlewareHandler(_logger_fn)

    @staticmethod
    def development() -> LoggerMiddleware:
        """Factory: DEBUG level with ``[nova-dev]`` prefix."""
        return LoggerMiddleware("[nova-dev]", LOG_LEVEL_DEBUG)


# ── Middleware function ───────────────────────────────────────────────────────

def _logger_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Log method, url, status, and latency around the inner handler."""
    var config = _mw_config_get(
        String(Python.import_module("sys")._nova_mw_logger_key)
    )
    var prefix = String(config["prefix"])
    var log_level = Int(py=Python.int(config["log_level"]))

    var method = req.method
    var url = req.url
    var start_ns = perf_counter_ns()

    _stderr_line(prefix + " IN  " + method + " " + url + " from " + req.client_ip())

    # At DEBUG the headers are worth having (why did auth fail?) — redacted
    # first, because Authorization/Cookie land in exactly the same log file
    # everything else does, and one debug session should not mean rotating
    # every credential that went through it.
    if log_level <= LOG_LEVEL_DEBUG:
        _stderr_line(prefix + " HDR " + method + " " + url + " " + redact_header_summary(req.headers))

    var resp = pipeline.next(req^)

    var elapsed_us = Float64(perf_counter_ns() - start_ns) / 1000.0
    var status = resp.status

    if status >= 500:
        _stderr_line(
            prefix + " OUT " + method + " " + url
            + " → " + String(status) + " (" + String(elapsed_us) + " μs)"
        )
    elif status >= 400:
        _stderr_line(
            prefix + " OUT " + method + " " + url
            + " → " + String(status) + " (" + String(elapsed_us) + " μs)"
        )
    elif log_level <= LOG_LEVEL_INFO:
        _stderr_line(
            prefix + " OUT " + method + " " + url
            + " → " + String(status) + " (" + String(elapsed_us) + " μs)"
        )

    return resp^


def _stderr_line(msg: String) raises:
    """Write a line to stderr — unbuffered."""
    var sys_mod = Python.import_module("sys")
    try:
        _ = sys_mod._nova_stderr.write(msg + "\n")
        _ = sys_mod._nova_stderr.flush()
    except:
        _ = sys_mod.stderr.write(msg + "\n")
        _ = sys_mod.stderr.flush()
