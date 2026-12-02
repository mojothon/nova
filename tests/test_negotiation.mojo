"""Tests for content negotiation (Accept header parsing).

Covers:
    - Empty / wildcard Accept → default JSON
    - JSON preference (with/without q)
    - HTML preference
    - Plain text preference
    - negotiate_response() builds correct Content-Type
    - Quality-value tie-breaking
"""

from std.python import Python, PythonObject
from std.collections import List

from nova.http.negotiation import (
    _lower,
    _media_rank,
    best_language_match,
    best_media_match,
    media_quality,
    parse_accept_list,
    parse_range,
    select_encoding,
    ContentHash,
    content_etag,
    etag_matches,
    not_modified,
    parse_etag_list,
    unmodified_since,
    weak_etag,
    weak_size_etag,
)
from nova.http.responses import negotiate, negotiate_response
from nova.testing.client import body_text


# ── Helpers ──────────────────────────────────────────────────────────


def _assert_eq(a: String, b: String, msg: String) raises:
    if a != b:
        raise Error("FAIL: " + msg + " — expected '" + b + "' got '" + a + "'")


def _assert_true(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


# ── negotiate() tests ─────────────────────────────────────────────────


def test_empty_accept_defaults_json() raises:
    """Empty Accept → application/json."""
    var fmt = negotiate("")
    _assert_eq(fmt, "application/json", "empty accept")
    print("[PASS] empty_accept_defaults_json")


def test_wildcard_accept_defaults_json() raises:
    """Accept: */* → application/json."""
    var fmt = negotiate("*/*")
    _assert_eq(fmt, "application/json", "wildcard accept")
    print("[PASS] wildcard_accept_defaults_json")


def test_json_preferred() raises:
    """Accept: application/json → application/json."""
    var fmt = negotiate("application/json")
    _assert_eq(fmt, "application/json", "json preferred")
    print("[PASS] json_preferred")


def test_html_preferred() raises:
    """Accept: text/html → text/html."""
    var fmt = negotiate("text/html")
    _assert_eq(fmt, "text/html", "html preferred")
    print("[PASS] html_preferred")


def test_plain_text_preferred() raises:
    """Accept: text/plain → text/plain."""
    var fmt = negotiate("text/plain")
    _assert_eq(fmt, "text/plain", "plain text preferred")
    print("[PASS] plain_text_preferred")


def test_json_with_q_value() raises:
    """Accept: text/html;q=0.9, application/json;q=1.0 → json (higher q)."""
    var fmt = negotiate("text/html;q=0.9, application/json;q=1.0")
    _assert_eq(fmt, "application/json", "json higher q wins")
    print("[PASS] json_with_q_value")


def test_html_higher_q() raises:
    """Accept: application/json;q=0.5, text/html;q=0.9 → html (higher q)."""
    var fmt = negotiate("application/json;q=0.5, text/html;q=0.9")
    _assert_eq(fmt, "text/html", "html higher q wins")
    print("[PASS] html_higher_q")


def test_multiple_types_json_first() raises:
    """JSON listed first without q still wins over text/*."""
    var fmt = negotiate("application/json, text/html")
    _assert_eq(fmt, "application/json", "json first no q")
    print("[PASS] multiple_types_json_first")


def test_html_with_spaces() raises:
    """Whitespace in Accept header is stripped."""
    var fmt = negotiate("  text/html ,  application/json  ")
    _assert_eq(fmt, "text/html", "html with spaces")
    print("[PASS] html_with_spaces")


# ── negotiate_response() tests ───────────────────────────────────────


def test_negotiate_response_json() raises:
    """Negotiate_response with JSON accept → JSON Content-Type."""
    var resp = negotiate_response(
        "application/json",
        json_data='{"msg":"hello"}',
        html_data="<h1>hello</h1>",
        text_data="hello",
    )
    var ct = String(resp.headers.get("Content-Type"))
    _assert_true(
        ct.startswith("application/json"), "Content-Type is json: " + ct
    )
    print("[PASS] negotiate_response_json")


def test_negotiate_response_html() raises:
    """Negotiate_response with HTML accept → HTML Content-Type."""
    var resp = negotiate_response(
        "text/html",
        json_data='{"msg":"hello"}',
        html_data="<h1>hello</h1>",
        text_data="hello",
    )
    var ct = String(resp.headers.get("Content-Type"))
    _assert_true(ct.startswith("text/html"), "Content-Type is html: " + ct)
    print("[PASS] negotiate_response_html")


def test_negotiate_response_text() raises:
    """Negotiate_response with text/plain accept → text/plain Content-Type."""
    var resp = negotiate_response(
        "text/plain",
        json_data='{"msg":"hello"}',
        html_data="<h1>hello</h1>",
        text_data="hello",
    )
    var ct = String(resp.headers.get("Content-Type"))
    _assert_true(
        ct.startswith("text/plain"), "Content-Type is text/plain: " + ct
    )
    print("[PASS] negotiate_response_text")


# ── Runner ───────────────────────────────────────────────────────────


def _bytes_of(text: String) raises -> List[UInt8]:
    var py = Python.import_module("builtins").bytes(
        PythonObject(text), PythonObject("utf-8")
    )
    var out = List[UInt8]()
    for i in range(py.__len__()):
        out.append(UInt8(Int(py=Python.int(py[i]))))
    return out^


def test_conditional_etag_and_date_axes() raises:
    """The conditional-request surface: validators + the precedence rule.

    ``not_modified`` exists as ONE function because its docstring says
    so: the precedence rule — If-None-Match decides whenever present,
    and a non-matching validator must NOT be rescued by a fresh-looking
    date — is the part that gets re-implemented wrong.  The whole
    surface had zero direct witnesses: only a compression route touched
    it end-to-end, and a route that never sends both headers walks
    neither the rescue nor the precedence fork.
    """
    # ── validators ──
    var etag_hello = content_etag(_bytes_of("hello world"))
    _assert_eq(etag_hello, '"779a65e7023cd2e7"', "FNV-1a/64 of 'hello world'")
    _assert_true(
        content_etag(_bytes_of("hello world")) == etag_hello,
        "the same bytes hash to the same validator",
    )
    _assert_true(
        content_etag(_bytes_of("hello worlds")) != etag_hello,
        "a one-byte change changes the validator",
    )

    # Chunked folding must agree with the one-shot hash: static files
    # fold per read-chunk while still validating the WHOLE body.
    var acc = ContentHash()
    acc.update(_bytes_of("hello"))
    acc.update(_bytes_of(" world"))
    _assert_eq(acc.etag(), etag_hello, "chunked folding == one-shot hash")

    _assert_eq(weak_size_etag(1024), 'W/"400"', "size-only weak validator")
    _assert_eq(
        weak_etag(1024, 1736937600000000000),
        'W/"400-181ad78b65050000"',
        "size+mtime weak validator",
    )

    # ── If-None-Match parsing ──
    var lst = parse_etag_list('W/"abc", "def"')
    _assert_true(
        len(lst) == 2 and lst[0] == "abc" and lst[1] == "def",
        "weak prefix and quotes are stripped, order kept",
    )
    var star = parse_etag_list("*")
    _assert_true(len(star) == 1 and star[0] == "*", "* stays itself")
    _assert_true(len(parse_etag_list("")) == 0, "an empty header parses empty")
    var sparse = parse_etag_list(' , "x" , ')
    _assert_true(
        len(sparse) == 1 and sparse[0] == "x", "blank pieces are skipped"
    )

    # ── matching ──
    _assert_true(etag_matches("*", '"x"'), "* matches any representation")
    _assert_true(
        etag_matches('W/"x"', '"x"'),
        "the comparison is weak: client W/ vs server strong",
    )
    _assert_true(etag_matches('"x"', '"x"'), "exact validators match")
    _assert_true(not etag_matches('"y"', '"x"'), "a different validator fails")
    _assert_true(
        not etag_matches('"x"', ""), "an empty server validator never matches"
    )
    _assert_true(not etag_matches("", '"x"'), "an empty header never matches")

    # ── the date axis ──
    _assert_true(
        unmodified_since(1000, "Thu, 01 Jan 1970 00:16:40 GMT"),
        "at-or-before is unmodified (whole-second compare)",
    )
    _assert_true(
        not unmodified_since(1001, "Thu, 01 Jan 1970 00:16:40 GMT"),
        "a later mtime IS modified",
    )
    _assert_true(
        not unmodified_since(1000, "not a date"),
        "a garbage date is ignored, not read as the epoch",
    )
    _assert_true(
        not unmodified_since(-1, "Thu, 01 Jan 1970 00:16:40 GMT"),
        "an origin with no date answers modified",
    )

    # ── the precedence rule ──
    _assert_true(
        not not_modified(
            '"x"',
            '"y"',
            last_modified=1000,
            if_modified_since="Thu, 01 Jan 1970 00:16:40 GMT",
        ),
        "a non-matching ETag must NOT be rescued by a fresh date",
    )
    _assert_true(
        not_modified('"x"', '"x"', last_modified=9999, if_modified_since="x"),
        "a matching ETag wins even when the date axis is unusable",
    )
    _assert_true(
        not_modified(
            '"x"',
            "",
            last_modified=1000,
            if_modified_since="Thu, 01 Jan 1970 00:16:40 GMT",
        ),
        "without If-None-Match the date axis decides",
    )
    print("[OK] test_conditional_etag_and_date_axes")


def _test_auto_negotiation_waves() raises:
    """Witnesses for the negotiation.mojo auto-mutant classes.

    Sections: q-value scaling, media ranking, encoding selection,
    language filtering, etag list parsing, conditional dates and
    range parsing.  Every guard flip here changes exactly one
    observable return value.
    """
    # -- _parse_q: dot split, empty whole, integer q, 1/2-digit scale --
    _assert_true(
        media_quality("text/html;q=0.75", "text/html") == 750,
        "q=0.75 scales to 750",
    )
    _assert_true(
        media_quality("text/html;q=.5", "text/html") == 500,
        "empty whole part still scales",
    )
    _assert_true(
        media_quality("text/html;q=5", "text/html") == 1000,
        "integer q clamps to Q_MAX",
    )
    # An UPPERCASE media type must match case-insensitively: _lower
    # runs over every byte, so 'A' (the first capital, ASCII 65) has
    # to fold too — a >= flip that starts the arm at 66 would leave
    # it unfolded and the lookup would answer 0 (not acceptable).
    _assert_true(
        media_quality("application/json", "APPLICATION/JSON") > 0,
        "an uppercase media type matches case-insensitively",
    )
    _assert_true(
        media_quality("text/html;q=0.5", "text/html") == 500,
        "1-digit fraction scale 100",
    )
    _assert_true(
        media_quality("text/html;q=0.25", "text/html") == 250,
        "2-digit fraction scale 10",
    )

    # -- media_quality guards --
    _assert_true(
        media_quality("text/html;q=0.5", "text/html") == 500,
        "non-empty items ranked",
    )
    _assert_true(
        media_quality("text/html;q=0.2, text/html;q=0.9", "text/html") == 900,
        "equal rank keeps higher q",
    )
    _assert_true(
        media_quality("text/*;q=0.2, text/html;q=0.1", "text/html") == 100,
        "specificity beats wildcard",
    )
    _assert_true(
        media_quality("text/html;q=0.4", "text/html") == 400,
        "type mismatch never matches",
    )
    _assert_true(
        media_quality("text/*;q=0.6", "text/html") == 600,
        "type/* ranks 2",
    )

    # -- best_media_match --
    _assert_eq(
        best_media_match("text/html", ["text/html"]),
        "text/html",
        "available list consulted",
    )
    _assert_eq(
        best_media_match("text/*", ["text/a", "text/b"]),
        "text/a",
        "q ties break on server order",
    )

    # -- select_encoding --
    _assert_eq(
        select_encoding("gzip", ["gzip"]),
        "gzip",
        "explicit encoding selected",
    )
    _assert_eq(
        select_encoding("identity", ["identity"]),
        "",
        "identity maps to no encoding",
    )
    _assert_eq(
        select_encoding("*", ["gzip"]),
        "gzip",
        "wildcard admits unnamed encoding",
    )
    _assert_eq(
        select_encoding("br;q=0.9", ["gzip", "br"]),
        "br",
        "exact name match wins",
    )
    _assert_eq(
        select_encoding("gzip;q=0.5, *;q=0.5", ["gzip", "br"]),
        "gzip",
        "refused encoding stays refused under *",
    )

    # -- best_language_match --
    _assert_eq(
        best_language_match("de", ["de-DE"]),
        "de-DE",
        "prefix range matches full tag",
    )
    _assert_eq(
        best_language_match("", ["de"]),
        "de",
        "empty header falls back to first",
    )
    _assert_eq(
        best_language_match("fr", ["de"]),
        "",
        "no match returns empty",
    )
    _assert_eq(
        best_language_match("de;q=0.9, en;q=0", ["de", "en"]),
        "de",
        "q=0 ranges are refused",
    )
    _assert_eq(
        best_language_match("*", ["de"]),
        "de",
        "wildcard takes first available",
    )
    _assert_eq(
        best_language_match("*;q=0.5, de;q=0.5", ["fr", "de"]),
        "fr",
        "wildcard and tie keep server order",
    )
    _assert_eq(
        best_language_match("de;q=0.5, *;q=0.5", ["fr", "de"]),
        "de",
        "later wildcard cannot demote an exact tag",
    )
    _assert_eq(
        best_language_match("de", ["de"]),
        "de",
        "exact tag matches",
    )
    _assert_eq(
        best_language_match("fr;q=0.4, de;q=0.4", ["fr", "de"]),
        "fr",
        "equal q keeps server order",
    )

    # -- parse_etag_list --
    _assert_true(
        len(parse_etag_list('"", "x"')) == 1,
        "empty quoted validator dropped",
    )
    _assert_true(
        parse_etag_list(',"x"')[0] == "x",
        "empty pieces dropped",
    )

    # -- unmodified_since --
    _assert_true(
        unmodified_since(0, "Thu, 01 Jan 1970 00:00:00 GMT"),
        "epoch date is a real date",
    )

    # -- parse_range --
    var r = parse_range("bytes=0-9", 10)
    _assert_true(
        r.present and r.satisfiable and r.start == 0 and r.end == 9,
        "plain range parsed",
    )
    var rs = parse_range("bytes=-5", 10)
    _assert_true(
        rs.satisfiable and rs.start == 5 and rs.end == 9,
        "suffix range parsed",
    )
    var ro = parse_range("bytes=100-", 200)
    _assert_true(
        ro.satisfiable and ro.start == 100 and ro.end == 199,
        "open-ended range parsed",
    )
    var r1 = parse_range("bytes=5-5", 10)
    _assert_true(
        r1.satisfiable and r1.start == 5 and r1.end == 5,
        "single-byte range satisfiable",
    )

    # -- _lower --
    _assert_eq(
        _lower("AZ"),
        "az",
        "A..Z range lowercased inclusive",
    )


def test_malformed_pieces_pin_the_reject_arms() raises:
    """`Malformed` entries land in the reject arms, not somewhere
    near them."""

    # -- a piece that starts with the parameter separator has no
    #    media type at all: it is dropped, not kept verbatim (86) --
    var pieces = parse_accept_list(";q=0.5")
    _assert_true(
        len(pieces) == 0,
        "a leading-semicolon piece is dropped, not appended raw",
    )

    # -- a suffix range asking for more bytes than the file has
    #    clamps to the whole file, it does not go negative (565) --
    var big = parse_range("bytes=-99999", 10)
    _assert_true(
        big.present and big.satisfiable,
        "an oversized suffix is still present and satisfiable",
    )
    _assert_true(
        big.start == 0 and big.end == 9,
        "an oversized suffix clamps to the whole file",
    )


# Tie-order and boundary pins for the all-ops comparison flips:
# rank tie keeps the higher q regardless of order, a star-slash-star
# pattern still ranks as a wildcard, an encoding tie keeps the first
# listed candidate, and a range starting exactly at EOF is 416.


def test_tie_order_and_boundary_pins() raises:
    _assert_true(
        media_quality("text/html;q=0.9, text/html;q=0.2", "text/html") == 900,
        "rank tie keeps the higher q even when listed first",
    )
    _assert_true(
        _media_rank("*/*", "text/html") == 1,
        "a star-slash-star pattern ranks as a wildcard",
    )
    var encs = List[String]()
    encs.append("gzip")
    encs.append("deflate")
    _assert_true(
        select_encoding("gzip; q=0.8, deflate; q=0.8", encs) == "gzip",
        "an encoding tie keeps the first listed candidate",
    )
    var r = parse_range("bytes=200-", 200)
    _assert_true(
        r.present and not r.satisfiable,
        "a range starting exactly at EOF is 416",
    )


def main() raises:
    test_conditional_etag_and_date_axes()
    test_malformed_pieces_pin_the_reject_arms()
    _test_auto_negotiation_waves()
    test_empty_accept_defaults_json()
    test_wildcard_accept_defaults_json()
    test_json_preferred()
    test_html_preferred()
    test_plain_text_preferred()
    test_json_with_q_value()
    test_html_higher_q()
    test_multiple_types_json_first()
    test_html_with_spaces()
    test_negotiate_response_json()
    test_negotiate_response_html()
    test_negotiate_response_text()
    test_tie_order_and_boundary_pins()
    print("\n=== Content Negotiation: ALL TESTS PASSED ===")
