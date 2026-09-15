"""Credential redaction — keep secrets out of logs, dumps and traces.

Two helpers do the work:

- :func:`is_sensitive_header` — is this header name credential-bearing?
- :func:`redact_value` — render ``"[secret, N bytes]"`` for a value.

Everything else composes them:

- :func:`redact_header_value` / :func:`redact_headers` — per-header, and a
  whole ``HeaderMap`` (transport view).
- :func:`redact_header_summary` — one-line rendering for structured logs,
  from the ``Dict[String, String]`` view middlewares see.
- :func:`redact_wire` — credential headers inside **raw** HTTP bytes.

Why raw bytes matter: the dumps you actually reach for during an incident
are raw — a ``curl -v`` transcript, a proxy trace, a captured response.
Redacting after parsing loses exactly the evidence you were trying to keep,
so :func:`redact_wire` masks values in place and leaves framing intact.

The byte count is kept on purpose. ``[secret, 32 bytes]`` still tells you
"a token *is* being sent" and lets you spot a truncated or swapped one,
without handing over the token itself — the same trade-off httpx makes.

``redact_wire`` is deliberately over-eager: it masks anything that *looks*
like a header line with a sensitive name, including occurrences inside a
body that resembles HTTP (multipart parts, embedded transcripts). Over-
redacting a log line costs an operator one header; under-redacting costs
the credential.

Example::

    from nova.security.redact import redact_headers, redact_wire

    var safe = redact_headers(headers^)
    print(redact_wire(wire_bytes^))
"""

from std.collections import Dict, List

from nova.http import HeaderMap


# ═══════════════════════════════════════════════════════════════════
#  Constants
# ═══════════════════════════════════════════════════════════════════

comptime REDACTED_PREFIX = "[secret, "
"""Opening of the placeholder. Byte count and ``]`` follow."""

comptime REDACTED_SUFFIX = " bytes]"
"""Closing of the placeholder."""


def sensitive_header_names() -> List[String]:
    """Header names whose values are credentials (lowercase).

    The list is intentionally short and boring: bearer tokens, cookies,
    and the handful of ``X-*`` conventions that carry secrets in the
    wild. Anything here is compared case-insensitively after trimming.
    """
    var names = List[String]()
    names.append("authorization")
    names.append("proxy-authorization")
    names.append("cookie")
    names.append("set-cookie")
    names.append("authentication")
    names.append("api-key")
    names.append("x-api-key")
    names.append("x-auth-token")
    names.append("x-csrf-token")
    names.append("x-xsrf-token")
    names.append("x-amz-security-token")
    names.append("x-goog-api-key")
    return names^


# ── Core predicates ───────────────────────────────────────────────


def is_sensitive_header(name: String) -> Bool:
    """Is ``name`` a credential-bearing header?

    Comparison is case-insensitive and tolerates surrounding whitespace,
    so ``" Authorization "``, ``"AUTHORIZATION"`` and ``"authorization"``
    all match.
    """
    var trimmed = String(name.strip())
    if trimmed == "":
        return False
    var key = String(trimmed.lower())
    var names = sensitive_header_names()
    for i in range(len(names)):
        if names[i] == key:
            return True
    return False


def redact_value(value: String) -> String:
    """Render ``value`` as ``[secret, N bytes]``.

    ``N`` is the **byte** length, so a multi-byte value still reports the
    size that went on the wire. An absent value renders as
    ``[secret, 0 bytes]`` rather than collapsing to nothing — a present
    but empty header is a different signal from a missing one.
    """
    return REDACTED_PREFIX + String(value.byte_length()) + REDACTED_SUFFIX


def redact_header_value(name: String, value: String) -> String:
    """Redact ``value`` when ``name`` carries a credential, else return it."""
    if is_sensitive_header(name):
        return redact_value(value)
    return value


# ── HeaderMap view (transport layer) ──────────────────────────────


def redact_headers_in_place(mut headers: HeaderMap) raises:
    """Replace credential header values in ``headers`` in place.

    ``HeaderMap`` exposes no key iteration, so this probes the known
    sensitive names — cheap (a dozen lookups) and side-effect free for
    every header not on the list.
    """
    var names = sensitive_header_names()
    for i in range(len(names)):
        var probe = names[i]
        try:
            if headers.contains(probe):
                headers.set(probe, redact_value(headers.get(probe)))
        except:
            continue


def redact_headers(var headers: HeaderMap) raises -> HeaderMap:
    """Return ``headers`` with credential values replaced.

    Owns the map you hand it (it is redacted in place and moved back out),
    so callers pass ownership::

        var safe = redact_headers(req.headers^)
    """
    redact_headers_in_place(headers)
    return headers^


# ── Dict view (middleware layer) ──────────────────────────────────


def redact_header_summary(
    headers: Dict[String, String], limit: Int = 0,
) raises -> String:
    """Render every header as ``name=value`` with credentials masked.

    This is the shape observability wants: one line, safe to emit, still
    complete enough to debug "why did auth fail?" without seeing the
    credential. ``limit`` caps how many entries are emitted (0 = all) for
    applications that paste headers into a Prometheus label or a span
    attribute with a size budget.
    """
    var out = String("")
    var emitted = 0
    var keys = List[String]()
    for k in headers.keys():
        keys.append(String(k))
    for i in range(len(keys)):
        var key = keys[i]
        if limit > 0 and emitted >= limit:
            break
        var raw = String(headers[key])
        if is_sensitive_header(key):
            raw = redact_value(raw)
        if emitted > 0:
            out += "; "
        out += key + "=" + raw
        emitted += 1
    if limit > 0 and len(keys) > limit:
        out += "; …+" + String(len(keys) - limit) + " more"
    return out


# ── Raw wire view ─────────────────────────────────────────────────


def redact_wire(var raw: List[UInt8]) raises -> String:
    """Mask credential headers inside raw HTTP bytes, return a log string.

    Accepts either direction — request bytes (``Authorization``,
    ``Cookie``) or response bytes (``Set-Cookie``). Line separators are
    preserved (``\\r\\n`` stays ``\\r\\n``) so the transcript still looks
    like the bytes that went out, and every line that resolves to a
    sensitive header name loses only its value.

    The byte count covers everything after the colon, attributes
    included: a ``Set-Cookie: sid=…; Path=/; HttpOnly`` line reports the
    whole remainder as one secret rather than re-assembling parts of it.
    Splitting attributes apart would mean parsing cookie grammar in a
    function whose entire job is *not* to interpret what it just read.
    """
    return _redact_text(_bytes_to_string(raw^))


def _bytes_to_string(bytes: List[UInt8]) raises -> String:
    """Bulk-copy ``List[UInt8]`` into a ``String`` (byte-exact round-trip)."""
    return String(unsafe_from_utf8=Span[UInt8, _](bytes))


def _redact_text(text: String) -> String:
    """Value-level redaction over a block of HTTP text."""
    if text == "":
        return ""
    var lines = text.split("\r\n")
    if len(lines) == 1:
        lines = text.split("\n")
    var out = String("")
    for i in range(len(lines)):
        var line = String(lines[i])
        if i > 0:
            out += "\r\n"
        out += _redact_line(line)
    return out


def _redact_line(line: String) -> String:
    """Redact one header-line candidate, pass everything else through."""
    var colon = line.find(":")
    if colon <= 0:
        return line
    var name = String(line[byte=0:colon])
    if not is_sensitive_header(name):
        return line
    # Count the value bytes, not the padding: "Authorization: Bearer x"
    # and "Authorization:Bearer x" must report the same length.
    var value = String(String(line[byte=colon + 1:]).strip())
    return name + ": " + redact_value(value)
