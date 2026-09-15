"""RFC 9457 problem details — one error shape for the whole framework.

Nova grew error bodies one endpoint at a time: ``{"error": "..."}`` from
the recovery middleware, ``{"status": N, "detail": "..."}`` from the
exception handler, ``{"detail": [...]}`` from validation, assorted
one-offs in the agent and A2A mounts. All of them are JSON, none of
them agree, and a client that wants to show a message has to know which
code path produced the response.

RFC 9457 (``application/problem+json``) is the shape the ecosystem
already agreed on, so this module is the single place that produces it:

    {
      "type": "about:blank",
      "title": "Not Found",
      "status": 404,
      "detail": "No route matches GET /nope",
      "instance": "/nope"
    }

Two rules keep it honest:

* ``type`` is a URI that identifies the problem *class*, defaulting to
  ``about:blank`` (i.e. "the status code is all there is to say").
* members beyond the five standard ones are **extension members** and
  are stored pre-rendered as JSON, never as strings that later get
  escaped twice.

Adoption is opt-in via
:class:`nova.middlewares.problem.ProblemDetailsMiddleware`: rewriting
every error response on the way out also normalises the bodies that
handlers still build by hand, and keeps the 1.0 promise that the
default response shape does not change under existing applications.
"""

from std.collections import List

from nova.core.json_escape import json_escape
from nova.http import Response


comptime PROBLEM_CONTENT_TYPE = "application/problem+json"
"""Media type every response from this module is served as."""

comptime DEFAULT_PROBLEM_TYPE = "about:blank"
"""RFC 9457's "no further semantics" problem type."""


# ── ProblemDetail ────────────────────────────────────────────────


struct ProblemDetail(Movable, Copyable):
    """One RFC 9457 problem object.

    Fields map to the five standard members. ``extra_json`` holds
    extension members as ready-to-emit JSON (see :func:`add_extra`).
    """

    var type: String
    """Problem type URI (``about:blank`` when the status says it all)."""

    var title: String
    """Short, human-readable summary of the problem *class*."""

    var status: Int
    """HTTP status code."""

    var detail: String
    """Explanation specific to *this* occurrence (escaped on output)."""

    var instance: String
    """URI reference identifying this occurrence (usually the path)."""

    var detail_json: String
    """Pre-rendered JSON for ``detail``, when the source was already JSON.

    Set when the value comes out of another JSON document: re-escaping
    it would turn ``\\"`` into ``\\\\\\"``.
    """

    var extra_json: String
    """Extension members, pre-rendered as ``,"name":value`` fragments."""

    def __init__(
        out self,
        status: Int,
        title: String,
        detail: String = "",
        instance: String = "",
        type: String = "about:blank",
    ):
        self.type = type
        self.title = title
        self.status = status
        self.detail = detail
        self.instance = instance
        self.detail_json = String("")
        self.extra_json = String("")

    def add_extra(mut self, name: String, json_value: String) raises:
        """Add an extension member.

        ``json_value`` is **already JSON** — ``'["a","b"]'``, ``'3'``,
        ``'"text"'`` — which is what keeps arrays and numbers from
        being flattened into strings.
        """
        self.extra_json += ',"'
        self.extra_json += json_escape(name)
        self.extra_json += '":'
        self.extra_json += json_value

    def to_json(self) raises -> String:
        """Render the problem object as a JSON document."""
        var out = String('{"type":"')
        out += json_escape(self.type)
        out += '","title":"'
        out += json_escape(self.title)
        out += '","status":'
        out += String(self.status)
        if self.detail_json.byte_length() > 0:
            out += ',"detail":'
            out += self.detail_json
        elif self.detail.byte_length() > 0:
            out += ',"detail":"'
            out += json_escape(self.detail)
            out += '"'
        if self.instance.byte_length() > 0:
            out += ',"instance":"'
            out += json_escape(self.instance)
            out += '"'
        out += self.extra_json
        out += "}"
        return out^

    def to_response(self) raises -> Response:
        """Render as a response with the problem+json content type."""
        var doc = self.to_json()
        var body = List[UInt8]()
        for b in doc.as_bytes():
            body.append(b)
        var resp = Response(status=self.status, body=body^)
        resp.headers.set("Content-Type", PROBLEM_CONTENT_TYPE)
        resp.headers.set("Content-Length", String(doc.byte_length()))
        return resp^


# ── Titles ───────────────────────────────────────────────────────


def title_for_status(status: Int) -> String:
    """The reason phrase for ``status``, for use as the problem title.

    Titles are for humans and must not leak internals, so this is a
    fixed table rather than whatever text a caller happened to have.
    """
    if status == 400:
        return String("Bad Request")
    if status == 401:
        return String("Unauthorized")
    if status == 403:
        return String("Forbidden")
    if status == 404:
        return String("Not Found")
    if status == 405:
        return String("Method Not Allowed")
    if status == 406:
        return String("Not Acceptable")
    if status == 408:
        return String("Request Timeout")
    if status == 409:
        return String("Conflict")
    if status == 413:
        return String("Content Too Large")
    if status == 415:
        return String("Unsupported Media Type")
    if status == 422:
        return String("Unprocessable Content")
    if status == 429:
        return String("Too Many Requests")
    if status == 500:
        return String("Internal Server Error")
    if status == 501:
        return String("Not Implemented")
    if status == 502:
        return String("Bad Gateway")
    if status == 503:
        return String("Service Unavailable")
    if status == 504:
        return String("Gateway Timeout")
    return String("Error")


# ── Constructors ─────────────────────────────────────────────────


def problem(
    status: Int,
    detail: String = "",
    instance: String = "",
    title: String = "",
    type: String = "about:blank",
) raises -> ProblemDetail:
    """Build a problem for ``status`` (title filled in when omitted)."""
    var use_title = title
    if use_title.byte_length() == 0:
        use_title = title_for_status(status)
    return ProblemDetail(
        status=status,
        title=use_title,
        detail=detail,
        instance=instance,
        type=type,
    )


def validation_problem(
    errors: List[String],
    instance: String = "",
) raises -> ProblemDetail:
    """422 with the individual field errors as an ``errors`` member.

    The array is the useful part — a client can render one message per
    field — so it is an extension member rather than a flattened
    string.
    """
    var p = problem(422, String(""), instance)
    var rendered = String("[")
    for i in range(len(errors)):
        if i > 0:
            rendered += ","
        rendered += '"'
        rendered += json_escape(String(errors[i]))
        rendered += '"'
    rendered += "]"
    p.add_extra("errors", rendered)
    if len(errors) == 1:
        p.detail = String(errors[0])
    return p^


# ── Legacy bodies ────────────────────────────────────────────────


def problem_from_body(
    status: Int,
    body: String,
    instance: String = "",
) raises -> ProblemDetail:
    """Build a problem from one of Nova's older error bodies.

    Recognises ``detail`` / ``error`` / ``message`` in that order and
    carries the value across **as JSON**, so an existing body that said
    ``{"detail": "no \\"such\\" user"}`` keeps its exact text instead
    of gaining a second layer of escaping.

    A body that is not JSON at all (an HTML 404 from a static mount, a
    bare ``Not Found``) becomes ``detail`` as plain text.
    """
    var p = problem(status, String(""), instance)

    var raw = _json_value_of(body, "detail")
    if raw.byte_length() == 0:
        raw = _json_value_of(body, "error")
    if raw.byte_length() == 0:
        raw = _json_value_of(body, "message")

    if raw.byte_length() > 0:
        if _starts_with(raw, "["):
            # Validation-shaped: the array is worth more than a summary.
            p.add_extra("errors", raw)
        else:
            p.detail_json = raw
        return p^

    var plain = _trim(body)
    if plain.byte_length() > 0:
        p.detail = _truncate(plain, 200)
    return p^


def _json_value_of(body: String, key: String) raises -> String:
    """Raw JSON text of ``key``'s value in ``body`` (``""`` when absent)."""
    var n = body.byte_length()
    var needle = String('"') + key + String('"')
    var at = body.find(needle)
    if at < 0:
        return String("")

    var p = body.unsafe_ptr()
    var i = at + needle.byte_length()
    while i < n and _is_json_space(Int(p[unsafe_offset=i])):
        i += 1
    if i >= n or Int(p[unsafe_offset=i]) != 58:  # ':'
        return String("")
    i += 1
    while i < n and _is_json_space(Int(p[unsafe_offset=i])):
        i += 1
    if i >= n:
        return String("")

    if Int(p[unsafe_offset=i]) == 34:  # '"' → string
        var start = i
        i += 1
        while i < n:
            var b = Int(p[unsafe_offset=i])
            if b == 92:  # backslash: skip the escaped byte
                i += 2
                continue
            if b == 34:
                i += 1
                break
            i += 1
        return String(body[byte=start:i])

    var start = i
    var depth = 0
    while i < n:
        var b = Int(p[unsafe_offset=i])
        if b == 91 or b == 123:  # '[' or '{'
            depth += 1
        elif b == 93 or b == 125:  # ']' or '}'
            if depth == 0:
                break
            depth -= 1
        elif b == 44 and depth == 0:  # ','
            break
        elif b == 34:  # a nested string: skip it whole
            i += 1
            while i < n:
                var c = Int(p[unsafe_offset=i])
                if c == 92:
                    i += 2
                    continue
                if c == 34:
                    break
                i += 1
        i += 1
    return String(body[byte=start:i])


def _is_json_space(b: Int) -> Bool:
    """Whether ``b`` is JSON whitespace."""
    return b == 32 or b == 9 or b == 10 or b == 13


def _starts_with(s: String, prefix: String) -> Bool:
    """Whether ``s`` begins with ``prefix``."""
    if s.byte_length() < prefix.byte_length():
        return False
    return String(s[byte=0 : prefix.byte_length()]) == prefix


def _trim(s: String) -> String:
    """``s`` without leading/trailing JSON whitespace."""
    var n = s.byte_length()
    var p = s.unsafe_ptr()
    var lo = 0
    var hi = n
    while lo < hi and _is_json_space(Int(p[unsafe_offset=lo])):
        lo += 1
    while hi > lo and _is_json_space(Int(p[unsafe_offset=hi - 1])):
        hi -= 1
    return String(s[byte=lo:hi])


def _truncate(s: String, limit: Int) -> String:
    """``s`` cut to ``limit`` bytes (control characters escaped out)."""
    if s.byte_length() <= limit:
        return String(s)
    return String(s[byte=0:limit]) + String("…")
