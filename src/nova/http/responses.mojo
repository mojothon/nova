"""Nova Layer 4: Response builders.

Uses the same ``HeaderMap.set()`` pattern as flare's own
``ok`` / ``ok_json`` response constructors in
``flare.http._server.responses``.

Struct auto-serialization via ``json_response[T]`` uses the
``json.prelude.serialize_json`` compile-time serializer — no manual
``dumps()`` or string concatenation needed.
"""

from flare.http import Response, Cookie
from std.collections import List, Optional
from std.memory import unsafe_memcpy
from json.prelude import serialize_json

from nova.http.negotiation import parse_accept_list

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


def allow_header(methods: List[String]) raises -> String:
    """Join *methods* into the value of an ``Allow`` header.

    ``["GET", "POST"]`` ⇒ ``"GET, POST"``.  RFC 9110 asks for a comma
    separated list; the whitespace after the comma is conventional and
    what every client prints back verbatim, so it is included here rather
    than left to each caller.
    """
    var out = String("")
    for i in range(len(methods)):
        if i > 0:
            out += ", "
        out += String(methods[i])
    return out^


def method_not_allowed(allow: String, detail: String = "") raises -> Response:
    """Build a 405 response carrying the mandatory ``Allow`` header.

    RFC 9110 §15.5.6 requires ``Allow`` on every 405: a client that only
    learns "not allowed" has to guess its way out, whereas the header
    tells it exactly which methods would have been accepted.  *allow* is
    the already-joined value (see :func:`allow_header`).

    Args:
        allow: ``Allow`` header value, e.g. ``"GET, POST"``.
        detail: Optional one-line human detail appended to the body.

    Returns:
        A ``Response`` with status 405 and both headers set.
    """
    var msg = String("Method Not Allowed")
    if detail != "":
        msg += ": " + detail
    var resp = Response(status=405, reason="Method Not Allowed")
    resp.body = _string_to_bytes(msg)
    resp.headers.set("Content-Type", "text/plain; charset=utf-8")
    resp.headers.set("Content-Length", String(msg.byte_length()))
    resp.headers.set("Server", "Nova/0.1 (Mojo)")
    resp.headers.set("Allow", allow)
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
#
# The parsing lives in :mod:`nova.http.negotiation` — pure Mojo, no Python
# hop per request.  What is left here is only the *policy*: which of the
# three built-in representations a given media range points at.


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

    When ``accept_header`` is empty, ``"*/*"``, lists nothing this
    server can produce, or refuses everything it can (``q=0``),
    ``"application/json"`` is returned — there is no "nothing" answer
    in this API, and silently failing a request because the client's
    ``Accept`` was unhelpful would be worse than a default.

    Quality values (``q=...``) decide the winner; ties go to whichever
    built-in type the client listed **first**, which is what caller code
    already relies on and is at least not arbitrary.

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

    var items = parse_accept_list(accept_header)
    var best_type = "application/json"
    var best_q = -1

    for i in range(len(items)):
        if items[i].q == 0:
            continue  # "never send me this"
        var builtin = _builtin_media(items[i].value)
        if builtin.byte_length() == 0:
            continue
        if items[i].q > best_q:
            best_q = items[i].q
            best_type = builtin

    return best_type


def _builtin_media(value: String) -> String:
    """Map one ``Accept`` entry onto the types this module can produce.

    Returns ``""`` for anything else — wildcards included. ``text/*``
    counts as ``text/plain`` because that is what earlier versions did
    and callers pass a plain-text body for it.
    """
    if value == "application/json" or value == "text/json":
        return "application/json"
    if value == "text/html" or value == "text/xhtml":
        return "text/html"
    if value == "text/plain" or value == "text/*":
        return "text/plain"
    return ""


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
