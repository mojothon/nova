"""Global exception handling (lives beside the HTTP surface it formats).

Provides ``http_exception()`` for raising typed HTTP errors from
handlers, and ``ExceptionHandler`` for registering custom error
response formats.  Inspired by FastAPI's ``HTTPException`` +
``@app.exception_handler()``.

Design:
    Handlers raise ``Error("HTTP:N:detail")`` via ``http_exception()``.
    ``NovaAppHandler.serve()`` catches every ``Error``, parses the
    status code from the message, and dispatches to the per-status-code
    handler registered with ``Nova.add_exception_handler()``.

    When no custom handler is registered for a given status code, a
    built-in JSON formatter produces::

        {"status": N, "detail": "message"}
"""

from nova.http import Response
from nova.http.problem import problem
from std.collections import Dict, Optional, Set


# ═══════════════════════════════════════════════════════════════════════════
#  HTTPException helpers
# ═══════════════════════════════════════════════════════════════════════════


@always_inline
def http_exception(status: Int, detail: String) raises -> Error:
    """Raise an HTTP error from a route handler.

    The error message is encoded as ``"HTTP:N:detail"`` so that the
    global exception handler in ``NovaAppHandler`` can recover the
    intended HTTP status code.

    Usage::

        def get_user(req) raises -> Response:
            var user = find_user(req.param("id"))
            if user.is_none:
                http_exception(404, "User not found")
            return json_response(user.value())

    Args:
        status: HTTP status code (e.g. 400, 404, 500).
        detail: Human-readable error message.
    """
    raise Error("HTTP:" + String(status) + ":" + detail)


def _parse_int(s: String) raises -> Int:
    """Parse a non-negative integer from an ASCII digit string.

    Raises ``Error`` on invalid input so the caller can fall back to 500.
    """
    var result = 0
    var bytes = s.as_bytes()
    var n = s.byte_length()
    if n == 0:
        raise Error("empty digit string")
    for i in range(n):
        var b = Int(bytes[i])
        if b >= 48 and b <= 57:  # '0'..'9'
            result = result * 10 + (b - 48)
        else:
            raise Error("non-digit character in status")
    return result


struct HTTPErrorInfo(Movable):
    """Parsed HTTP error details — returned by ``_parse_http_error``."""
    var status_code: Int
    var detail: String

    def __init__(out self, status_code: Int = 500, detail: String = ""):
        self.status_code = status_code
        self.detail = detail


def _parse_http_error(msg: String) raises -> HTTPErrorInfo:
    """Extract status code and detail from an HTTP-exception message.

    When the message does **not** start with ``"HTTP:"`` it is treated
    as an internal server error (status 500, original message as detail).
    """
    if not msg.startswith("HTTP:"):
        return HTTPErrorInfo(500, msg)
    var rest = msg[byte=5 : msg.byte_length()]
    var colon = rest.find(":")
    if colon <= 0:
        return HTTPErrorInfo(500, msg)
    var code_str = rest[byte=0 : colon]
    var detail = rest[byte=colon + 1 : rest.byte_length()]
    try:
        var code = _parse_int(String(code_str))
        return HTTPErrorInfo(code, String(detail))
    except:
        return HTTPErrorInfo(500, msg)


# ═══════════════════════════════════════════════════════════════════════════
#  Exception handler infrastructure
# ═══════════════════════════════════════════════════════════════════════════


struct ExceptionHandler(Movable, Copyable):
    """Wraps an exception-handler function pointer.

    """
    var f: def(String, String, Int, String) raises thin -> Response

    @always_inline
    def __init__(
        out self,
        f: def(String, String, Int, String) raises thin -> Response,
    ):
        self.f = f


def _default_error_response(
    status: Int,
    detail: String,
    instance: String = "",
) raises -> Response:
    """Built-in error response used when no custom handler is registered.

    Produces an :rfc:`9457` ``application/problem+json`` document::

        {"type":"about:blank","title":"Not Found","status":404,
         "detail":"...","instance":"/nope"}

    This is the default the whole framework ships with (V2-01), so a
    client sees one error shape without installing
    :class:`nova.middlewares.problem.ProblemDetailsMiddleware`.  Escaping
    is :func:`nova.core.json_escape.json_escape`'s job, reached through
    :func:`nova.http.problem.problem` — the version that used to live
    here handled the double quote, the backslash, newline and ``\t`` and
    copied everything else through, which is how a detail containing a
    carriage return produced a response that is not valid JSON at all.

    ``instance`` is the request path when the caller has one; an empty
    string omits the member rather than emitting ``"instance":""``.
    """
    return problem(status=status, detail=detail, instance=instance).to_response()


def _format_error_text(status: Int, detail: String) raises -> Response:
    """Plain-text error response for headers-only handlers."""
    from nova.http.responses import text

    var label = _status_label(status)
    return text(String(status) + " " + label + "\n" + detail + "\n", status)


def _status_label(status: Int) -> String:
    """Return a human-readable label for common HTTP status codes."""
    if status == 400:
        return "Bad Request"
    elif status == 401:
        return "Unauthorized"
    elif status == 403:
        return "Forbidden"
    elif status == 404:
        return "Not Found"
    elif status == 405:
        return "Method Not Allowed"
    elif status == 409:
        return "Conflict"
    elif status == 422:
        return "Unprocessable Entity"
    elif status == 429:
        return "Too Many Requests"
    elif status >= 500:
        return "Internal Server Error"
    return ""
