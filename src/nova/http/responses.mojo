"""Nova Layer 4: Response builders.

Uses the same ``HeaderMap.set()`` pattern as flare's own
``ok`` / ``ok_json`` response constructors in
``flare.http._server.responses``.

Struct auto-serialization via ``json_response[T]`` uses the
``json.prelude.serialize_json`` compile-time serializer — no manual
``dumps()`` or string concatenation needed.
"""

from std.python import Python, PythonObject
from flare.http import Response, Cookie
from std.collections import List, Optional
from std.memory import unsafe_memcpy
from json.prelude import serialize_json

# -- String-to-bytes helper --------------------------------------------------


@always_inline
def _string_to_bytes(s: String) raises -> List[UInt8]:
    """Bulk-copy a ``String``'s bytes into ``List[UInt8]``.

    One allocation, one ``memcpy`` — the same pattern flare uses in
    ``_string_to_bytes`` inside ``_server/responses.mojo``.
    """
    var n = s.byte_length()
    var body_bytes = List[UInt8]()
    if n == 0:
        return body_bytes^
    body_bytes.resize(n, UInt8(0))
    var src = s.as_bytes()
    unsafe_memcpy(dest=body_bytes.unsafe_ptr(), src=src.unsafe_ptr(), count=n)
    return body_bytes^


# -- Public response builders ------------------------------------------------


def json(data: String, status: Int = 200) raises -> Response:
    """Build a JSON response with ``Content-Type`` set automatically.

    Sends ``X-Content-Type-Options: nosniff`` by default: without it a
    browser may MIME-sniff a JSON payload and execute it as HTML — the
    classic JSON-hijacking vector.  The header is set here so every
    ``json()``-built response (including ``json_response`` /
    ``json_response_list`` / ``negotiate_response``) carries it unless
    the app overrides it explicitly.
    """
    var resp = Response(status=status, body=_string_to_bytes(data))
    resp.headers.set("Content-Type", "application/json; charset=utf-8")
    resp.headers.set("X-Content-Type-Options", "nosniff")
    resp.headers.set("Server", "Nova/0.1 (Mojo)")
    return resp^


def html(data: String, status: Int = 200) raises -> Response:
    """Build an HTML response."""
    var resp = Response(status=status, body=_string_to_bytes(data))
    resp.headers.set("Content-Type", "text/html; charset=utf-8")
    resp.headers.set("Server", "Nova/0.1 (Mojo)")
    return resp^


def text(data: String, status: Int = 200) raises -> Response:
    """Build a plain-text response."""
    var resp = Response(status=status, body=_string_to_bytes(data))
    resp.headers.set("Content-Type", "text/plain; charset=utf-8")
    resp.headers.set("Server", "Nova/0.1 (Mojo)")
    return resp^


def redirect(url: String, status: Int = 302) raises -> Response:
    """Build an HTTP redirect response.

    Args:
        url: The redirect target URL.
        status: HTTP status code (default 302 Found).

    Returns:
        A ``Response`` with the ``Location`` header set.
    """
    var resp = Response(status=status)
    resp.headers.set("Location", url)
    return resp^


def set_cookie(mut resp: Response, cookie: Cookie) raises:
    """Set a ``Set-Cookie`` header on the response.

    Convenience shortcut equivalent to ``resp.set_cookie(cookie)``,
    for use with ``flare.http.Cookie``::

        var resp = json(...)
        set_cookie(resp, Cookie("session", "abc123", http_only=True))

    Args:
        resp: The response on which to set the cookie.
        cookie: The ``Cookie`` object to set.
    """
    resp.set_cookie(cookie.copy())


# -- Struct auto-serialization -----------------------------------------------


def json_response[T: Movable](model: T, status: Int = 200) raises -> Response:
    """Auto-serialize a Mojo struct to a JSON response.

    Uses ``json.prelude.serialize_json[T]`` — compile-time reflection
    maps every ``var`` field to a JSON key/value pair.  No manual
    ``dumps()`` or string concatenation needed.

    Usage::

        struct UserCreate:
            var name: String
            var email: String

        def handler(req) raises -> Response:
            var user = UserCreate("Alice", "alice@ex.com")
            return json_response(user, 201)

    Parameters:
        T: The struct type to serialize (must be ``Movable``).

    Args:
        model: The struct instance to serialize.
        status: HTTP status code (default ``200``).

    Returns:
        ``Response`` with ``Content-Type: application/json``.
    """
    var s = serialize_json[T](model)
    return json(s, status)


def json_response_list[
    T: Movable,
](models: List[T], status: Int = 200) raises -> Response:
    """Auto-serialize a ``List[T]`` of structs as a JSON array response.

    Builds a ``[...]`` JSON array by calling ``serialize_json[T]``
    on each element and joining with commas.

    Usage::

        def list_users(req) raises -> Response:
            var users = session.query[User]().all()
            return json_response_list(users)

    Parameters:
        T: The struct type of the list elements (must be ``Movable``).

    Args:
        models: List of struct instances to serialize.
        status: HTTP status code (default ``200``).

    Returns:
        ``Response`` with ``Content-Type: application/json``.
    """
    var n = len(models)
    if n == 0:
        return json("[]", status)
    var body = "["
    for i in range(n):
        if i > 0:
            body += ","
        body += serialize_json[T](models[i])
    body += "]"
    return json(body, status)


# -- Content Negotiation ------------------------------------------------------
# Based on the ``Accept`` request header, auto-select the best response
# format.  Inspired by Express ``res.format()`` and Gin ``c.NegotiateFormat()``.


def negotiate(
    accept_header: String,
    json_data: String = "",
    html_data: String = "",
    text_data: String = "",
) raises -> String:
    """Determine the best content type from an ``Accept`` header.

    Parses the ``Accept`` header value (e.g.
    ``"text/html, application/json;q=0.9, */*;q=0.8"``) and
    returns the preferred MIME type among:

    * ``"application/json"``
    * ``"text/html"``
    * ``"text/plain"``

    When ``accept_header`` is empty or ``"*/*"``, defaults to
    ``"application/json"``.  Quality values (``q=...``) are
    respected for tie-breaking, but only the three built-in
    types are considered.

    Args:
        accept_header: Value of the ``Accept`` request header.
        json_data: Reserved for future use.
        html_data: Reserved for future use.
        text_data: Reserved for future use.

    Returns:
        The preferred MIME type string.

    Usage::

        var accept = req.header("Accept")
        var fmt = negotiate(accept)
        if fmt == "text/html":
            return html(page)
        return json(data)

    The chosen format determines the returned response body.
    """
    if accept_header == "" or accept_header == "*/*":
        return "application/json"

    # Use Python for all string parsing (avoid Mojo StringSlice issues)
    var py_strip = Python.evaluate("lambda s: s.strip()")
    var py_split_media = Python.evaluate(
        "lambda part: part.split(';')[0].strip()"
    )
    var py_parse_q = Python.evaluate(
        "lambda part: float(part.split(';')[1].strip().split('=')[1]) "
        "if ';' in part and 'q=' in part.split(';')[1] else 1.0"
    )

    var py_accept = PythonObject(accept_header)
    var parts = py_accept.split(",")

    var best_type = "application/json"
    var best_q = PythonObject(-1.0)

    for i in range(len(parts)):
        var part = py_strip(parts[i])
        var media_type = String(py_split_media(part))

        # Parse q value
        var q_val = py_parse_q(part)

        # Normalize media type (use Mojo string compares)
        var norm = media_type
        if norm == "application/json" or norm == "text/json":
            var cmp = Python.evaluate("lambda a,b: a > b")(q_val, best_q)
            if Int(py=Python.int(cmp)) == 1:
                best_type = "application/json"
                best_q = q_val
        elif norm == "text/html" or norm == "text/xhtml":
            var cmp = Python.evaluate("lambda a,b: a > b")(q_val, best_q)
            if Int(py=Python.int(cmp)) == 1:
                best_type = "text/html"
                best_q = q_val
        elif norm == "text/plain" or norm == "text/*":
            var cmp = Python.evaluate("lambda a,b: a > b")(q_val, best_q)
            if Int(py=Python.int(cmp)) == 1:
                best_type = "text/plain"
                best_q = q_val

    return best_type


def negotiate_response(
    accept_header: String,
    json_data: String,
    html_data: String = "",
    text_data: String = "",
    status: Int = 200,
) raises -> Response:
    """Build a response auto‑negotiated from the ``Accept`` header.

    Selects the format via :func:`negotiate`, then wraps the
    corresponding body in the correct ``Content-Type`` response.

    Args:
        accept_header: ``Accept`` request header value.
        json_data: Body to use for ``application/json``.
        html_data: Body to use for ``text/html``.
        text_data: Body to use for ``text/plain``.
        status: HTTP status code (default ``200``).

    Returns:
        ``Response`` with the negotiated ``Content-Type`` and body.

    Usage::

        def handler(req) raises -> Response:
            return negotiate_response(
                req.header("Accept"),
                json_data='{"message": "hello"}',
                html_data="<h1>hello</h1>",
                text_data="hello",
            )

    The negotiated content is returned with the matching ``Content-Type``.
    """
    var fmt = negotiate(accept_header, json_data, html_data, text_data)
    if fmt == "text/html" and html_data != "":
        return html(html_data, status)
    if fmt == "text/plain" and text_data != "":
        return text(text_data, status)
    return json(json_data, status)
