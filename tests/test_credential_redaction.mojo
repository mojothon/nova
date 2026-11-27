"""Credential redaction — log safety for ``Authorization``/``Cookie``.

The rule being defended: a log line, a trace dump or a debug header
summary may say *that* a credential was present and *how big* it was,
never what it was. Everything here asserts the negative (the token is
nowhere in the output) as well as the positive (the shape is right),
because a redactor that drops the whole header also passes the negative
check — and tells you nothing.

Two entry points, because two layers print headers:

- :func:`redact_headers` / :func:`redact_header_value` — transport view
  (``HeaderMap``).
- :func:`redact_header_summary` — the ``Dict`` view a middleware has,
  which is what ``LoggerMiddleware`` emits at DEBUG.
- :func:`redact_wire` — raw bytes, for transport traces.
"""

from std.collections import Dict, List

from nova.http import HeaderMap

from nova.security.redact import (
    is_sensitive_header,
    redact_value,
    redact_header_value,
    redact_headers,
    redact_headers_in_place,
    redact_header_summary,
    redact_wire,
    sensitive_header_names,
)
from nova.testing.check import check


comptime TOKEN = "Bearer SUPER-SECRET-TOKEN-1234"
"""Fake credential. Long enough that a truncated leak is easy to spot."""

comptime REQUEST_WIRE = "GET /v1/me HTTP/1.1\r\nHost: api.example.com\r\nAuthorization: Bearer SUPER-SECRET-TOKEN-1234\r\nCookie: sid=session-abc\r\nAccept: application/json\r\n\r\n"

comptime RESPONSE_WIRE = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nSet-Cookie: sid=session-abc; Path=/; HttpOnly\r\n\r\n{\"ok\":true}"


# ── Detection ────────────────────────────────────────────────────


def case_detects_every_known_credential_name() raises:
    """Each name on the list is caught, in whatever casing or padding."""
    var names = sensitive_header_names()
    check(len(names) > 0, "the sensitive-name list must not be empty")
    for i in range(len(names)):
        var name = names[i]
        check(is_sensitive_header(name), "should detect " + name)
        check(is_sensitive_header(String(name.upper())), "should detect upper " + name)


def case_detection_is_case_and_space_insensitive() raises:
    """``" Authorization "`` and ``"AUTHORIZATION"`` are the same header."""
    check(is_sensitive_header(" Authorization "), "padding must not hide a credential")
    check(is_sensitive_header("AUTHORIZATION"), "case must not hide a credential")
    check(is_sensitive_header("cOoKiE"), "cookie detection must be case-insensitive")
    check(is_sensitive_header("Set-Cookie"), "responses carry cookies too")


def case_ordinary_headers_are_left_alone() raises:
    """Not everything is a secret — over-redaction hides real bugs."""
    check(not is_sensitive_header("Accept"), "Accept is not a credential")
    check(not is_sensitive_header("Content-Type"), "Content-Type is not a credential")
    check(not is_sensitive_header("X-Request-ID"), "trace ids are not credentials")
    check(not is_sensitive_header(""), "an empty name is not a credential")


# ── Value rendering ──────────────────────────────────────────────


def case_placeholder_reports_byte_length() raises:
    """``[secret, N bytes]`` — N is the byte length, not the char count."""
    check(
        redact_value("abcd") == "[secret, 4 bytes]",
        "four bytes should report four bytes",
    )
    check(
        redact_value("") == "[secret, 0 bytes]",
        "an empty value is still a present header",
    )
    # "é" is two bytes: the length that matters is the one on the wire.
    check(
        redact_value("é") == "[secret, 2 bytes]",
        "multi-byte values should report byte length",
    )


def case_placeholder_never_contains_the_value() raises:
    """The whole point: the credential does not survive rendering."""
    var rendered = redact_value(TOKEN)
    check(rendered.find("SUPER-SECRET") < 0, "the token must not appear in the placeholder")
    check(rendered.find("Bearer") < 0, "not even the scheme should survive")


def case_non_sensitive_values_pass_through() raises:
    """``redact_header_value`` only rewrites what it must."""
    check(
        redact_header_value("Accept", "application/json") == "application/json",
        "ordinary headers keep their value",
    )
    check(
        redact_header_value("Authorization", TOKEN) == "[secret, 30 bytes]",
        "credential headers lose theirs",
    )


# ── HeaderMap view ───────────────────────────────────────────────


def case_headers_map_is_redacted_in_place() raises:
    """A map can be scrubbed before anything prints it."""
    var headers = HeaderMap()
    headers.set("Authorization", TOKEN)
    headers.set("Cookie", "sid=session-abc")
    headers.set("Accept", "application/json")
    redact_headers_in_place(headers)
    check(
        headers.get("Authorization") == "[secret, 30 bytes]",
        "Authorization should be masked",
    )
    check(
        headers.get("Cookie") == "[secret, 15 bytes]",
        "Cookie should be masked",
    )
    check(
        headers.get("Accept") == "application/json",
        "everything else should be untouched",
    )


def case_headers_map_owner_variant_matches() raises:
    """``redact_headers`` (owned map) and the in-place form agree."""
    var headers = HeaderMap()
    headers.set("Authorization", TOKEN)
    var safe = redact_headers(headers^)
    check(
        safe.get("Authorization") == "[secret, 30 bytes]",
        "the owned variant should mask the same way",
    )


# ── Dict view (middleware / observability) ───────────────────────


def case_summary_masks_credentials() raises:
    """One log line listing headers, safe to emit."""
    var headers = Dict[String, String]()
    headers["Authorization"] = TOKEN
    headers["Cookie"] = "sid=session-abc"
    headers["Accept"] = "application/json"
    var line = redact_header_summary(headers)
    check(line.find("SUPER-SECRET") < 0, "no token in the summary")
    check(line.find("session-abc") < 0, "no session id in the summary")
    check(line.find("[secret, 30 bytes]") >= 0, "the token is reported by size")
    check(line.find("Accept=application/json") >= 0, "ordinary headers still readable")


def case_summary_honours_a_limit() raises:
    """A size budget may not buy you the credential back."""
    var headers = Dict[String, String]()
    headers["Authorization"] = TOKEN
    headers["B"] = "b"
    headers["C"] = "c"
    var line = redact_header_summary(headers, limit=2)
    check(line.find("SUPER-SECRET") < 0, "truncation must not expose the credential")
    check(line.find("; …+1 more") >= 0, "the reader should know entries were dropped")


# ── Raw wire view ────────────────────────────────────────────────


def case_wire_request_credentials_are_masked() raises:
    """A pasted request transcript does not carry the token."""
    var raw = _bytes_of(REQUEST_WIRE)
    var printed = redact_wire(raw^)
    check(printed.find("SUPER-SECRET") < 0, "no Authorization value in the transcript")
    check(printed.find("session-abc") < 0, "no Cookie value in the transcript")
    check(printed.find("Authorization: [secret, 30 bytes]") >= 0, "the header is still named")
    check(printed.find("Cookie: [secret, 15 bytes]") >= 0, "so is the cookie")
    check(printed.find("Accept: application/json") >= 0, "ordinary headers survive")
    check(printed.find("GET /v1/me HTTP/1.1") >= 0, "framing is preserved")


def case_wire_response_credentials_are_masked() raises:
    """The response direction matters just as much: ``Set-Cookie``."""
    var raw = _bytes_of(RESPONSE_WIRE)
    var printed = redact_wire(raw^)
    check(printed.find("session-abc") < 0, "no session cookie in the transcript")
    check(printed.find("Set-Cookie: [secret, 33 bytes]") >= 0, "Set-Cookie is masked")
    check(printed.find("HTTP/1.1 200 OK") >= 0, "the status line is preserved")
    check(printed.find("{\"ok\":true}") >= 0, "the body is preserved verbatim")


def case_wire_lf_only_transcript_is_still_redacted() raises:
    """A transcript captured with bare LF must be redacted too.

    ``_redact_text`` first splits on CRLF; a text with no CRLF at all
    yields one element and the LF split takes over.  Without that
    fallback the whole transcript is a single "line", its first colon
    belongs to the request line, and nothing is masked.
    """
    var raw = _bytes_of(
        "GET /v1/me HTTP/1.1\nHost: api.example.com\nAuthorization: "
        + TOKEN
        + "\nCookie: sid=session-abc\n"
    )
    var printed = redact_wire(raw^)
    check(printed.find("SUPER-SECRET") < 0, "LF-only lines lose the token")
    check(printed.find("session-abc") < 0, "LF-only lines lose the cookie")
    check(
        printed.find("Authorization: [secret, 30 bytes]") >= 0,
        "the masked header is still named",
    )
    check(
        printed.find("Host: api.example.com") >= 0,
        "ordinary LF lines survive verbatim",
    )


def case_wire_keeps_the_line_terminators() raises:
    """A transcript still looks like the bytes that went out."""
    var raw = _bytes_of(REQUEST_WIRE)
    var printed = redact_wire(raw^)
    check(printed.find("\r\n") >= 0, "CRLF should survive redaction")


def case_wire_over_redacts_rather_than_under() raises:
    """Anything that looks like a credential header loses its value.

    Deliberate: a body that embeds an ``Authorization:`` line (multipart
    part, captured transcript) is safer masked than printed.
    """
    var raw = _bytes_of(
        "POST /upload HTTP/1.1\r\nContent-Type: text/plain\r\n\r\nAuthorization: "
        + TOKEN
        + "\r\n"
    )
    var printed = redact_wire(raw^)
    check(
        printed.find("SUPER-SECRET") < 0,
        "a credential-looking line inside a body is masked too",
    )


# ── Internals ────────────────────────────────────────────────────


def _bytes_of(text: String) -> List[UInt8]:
    """UTF-8 bytes of ``text``."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def main() raises:
    """Run every redaction case."""
    print("[nova.security] credential redaction")
    case_detects_every_known_credential_name()
    case_detection_is_case_and_space_insensitive()
    case_ordinary_headers_are_left_alone()
    case_placeholder_reports_byte_length()
    case_placeholder_never_contains_the_value()
    case_non_sensitive_values_pass_through()
    case_headers_map_is_redacted_in_place()
    case_headers_map_owner_variant_matches()
    case_summary_masks_credentials()
    case_summary_honours_a_limit()
    case_wire_request_credentials_are_masked()
    case_wire_response_credentials_are_masked()
    case_wire_lf_only_transcript_is_still_redacted()
    case_wire_keeps_the_line_terminators()
    case_wire_over_redacts_rather_than_under()
    print("PASS: credential redaction")
