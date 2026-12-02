"""RecoveryMiddleware — panic recovery for Nova.

Wraps the downstream pipeline in try/except so any uncaught exception
becomes a structured 500 JSON error response instead of crashing the
server.

Usage::

    var recovery = RecoveryMiddleware()
    app.add_middleware(recovery.install()^)

    # Custom error response builder:
    var recovery = RecoveryMiddleware(_my_500_handler)
    app.add_middleware(recovery.install()^)
"""

from nova.http import Response

from nova.core.request import NovaRequest
from nova.core.json_escape import json_escape
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.http.problem import problem
from std.collections import List
from std.sys import stderr
from nova.middlewares.configs import RecoveryConfig, middleware_config_recovery


# ── RecoveryMiddleware ───────────────────────────────────────────────────────

struct RecoveryMiddleware(Movable, Copyable):
    """Catch unhandled exceptions and return a structured error.

    Fields:
        include_detail: When True, include the exception message in
            the response body (useful for dev; disable in production).
        custom_handler: Optional Python callable ``(status, detail) → str``
            for custom error body formatting. When absent, uses the
            default ``{"error": "Internal Server Error"}`` JSON.
        log_to_stderr: When True, write exception details to stderr.
    """

    var include_detail: Bool
    var log_to_stderr: Bool

    def __init__(out self):
        self.include_detail = False
        self.log_to_stderr = True

    def __init__(
        out self,
        include_detail: Bool,
        log_to_stderr: Bool,
    ):
        self.include_detail = include_detail
        self.log_to_stderr = log_to_stderr

    def install(mut self) raises -> MiddlewareHandler:
        """Return a ``MiddlewareHandler`` carrying this instance's config."""
        var config = RecoveryConfig(self.include_detail, self.log_to_stderr)
        return MiddlewareHandler(
            _recovery_fn,
            middleware_config_recovery(config^),
            python_free=True,
        )


# ── Middleware function ──────────────────────────────────────────────────────

def _recovery_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Catch exceptions and return 500 JSON."""
    var config = pipeline.cfg().value()[].recovery.copy()
    var include_detail = config.include_detail
    var log_to_stderr = config.log_to_stderr

    var url = req.url
    var method = req.method

    try:
        return pipeline.next(req^)
    except e:
        var err_str = String(e)
        if log_to_stderr:
            _stderr_line(
                "[Recovery] EXCEPTION " + method + " " + url
                + " | " + err_str
            )
        return _error_response(err_str, include_detail)


def _error_response(detail: String, include_detail: Bool) raises -> Response:
    """Build a 500 error response.

    ``application/problem+json`` like every other default error body in
    Nova (V2-01): an uncaught exception is one more thing that went wrong,
    not a reason to invent a fourth error shape.  ``include_detail`` is
    what puts the exception text in ``detail`` — without it the document
    is just the status, which is what production wants.
    """
    var text = detail if include_detail else String("")
    return problem(500, text).to_response()


def _escape_json(s: String) -> String:
    """Escape ``s`` for a JSON string literal.

    Delegates to :func:`nova.core.json_escape.json_escape`. The
    hand-rolled version that used to live here rebuilt the string one
    byte at a time with ``chr``, which re-encoded non-ASCII: an error
    detail containing ``café`` reached the client as ``cafÃ©``.
    """
    return json_escape(s)

def _stderr_line(msg: String) raises:
    """Write to stderr — native, unbuffered.

    This used to go through ``sys.stderr`` (plus a ``sys._nova_stderr``
    override slot nothing ever set), which meant an ``import_module`` per
    logged error.
    """
    print(msg, file=stderr)
