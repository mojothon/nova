"""Content negotiation and conditional requests — one algorithm, five dialects.

The primitives in :mod:`nova.http.negotiation` are pure functions over
header strings, so most of this file needs no server. The last section
does use one, because a decision that never reaches a response is worth
exactly nothing: what matters is that ``StaticFiles`` answers 304 / 206 /
416 with the headers the RFCs ask for, not merely that it could.

The awkward cases carry the most weight here — ``q=0`` meaning "never",
a range past EOF being a 416 rather than a truncated 200, and an
unsatisfiable range winning over a matching validator. Those are the
decisions a lazy implementation gets wrong while still looking right
on the happy path.
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.app import Nova
from nova.http import HeaderMap
from nova.http.negotiation import (
    best_language_match,
    best_media_match,
    content_etag,
    content_range_value,
    etag_matches,
    media_quality,
    parse_accept_list,
    parse_etag_list,
    parse_range,
    select_encoding,
    unsatisfied_range_value,
    not_modified,
    unmodified_since,
    weak_etag,
)
from nova.http.responses import negotiate
from nova.http.static import StaticFiles
from nova.testing import TestClient, body_text
from nova.testing.check import check


# ── Accept lists ─────────────────────────────────────────────────


def case_accept_list_keeps_the_media_and_the_q() raises:
    """``;charset=`` is noise here; ``;q=`` is the whole point."""
    var items = parse_accept_list("text/html;charset=utf-8, application/json;q=0.5")
    check(len(items) == 2, "two entries")
    check(String(items[0].value) == "text/html", "first value is text/html")
    check(items[0].q == 1000, "an unqualified entry is q=1.0")
    check(String(items[1].value) == "application/json", "second value is json")
    check(items[1].q == 500, "q=0.5 is 500 thousandths")


def case_empty_and_blank_entries_vanish() raises:
    """``Accept: ,, `` is not two entries called ``""``."""
    check(len(parse_accept_list("")) == 0, "empty header → no entries")
    check(len(parse_accept_list(" , , ")) == 0, "blank entries are skipped")


def case_q_parsing_is_thousandths_and_never_imaginative() raises:
    """Reproducible integers, clamped; anything unparseable means refused."""
    check(parse_accept_list("a/b;q=1")[0].q == 1000, "q=1 is 1000")
    check(parse_accept_list("a/b;q=0")[0].q == 0, "q=0 is 0")
    check(parse_accept_list("a/b;q=0.75")[0].q == 750, "q=0.75 is 750")
    check(parse_accept_list("a/b;q=0.1234")[0].q == 123, "extra digits are dropped")
    check(parse_accept_list("a/b;Q=0.25")[0].q == 250, "capital Q works")
    check(parse_accept_list("a/b;q=2")[0].q == 1000, "q above 1 clamps to 1")
    check(parse_accept_list("a/b;q=nope")[0].q == 0, "garbage q means refused")
    check(
        parse_accept_list("a/b;q=1.2x")[0].q == 0,
        "garbage in the fraction also means refused",
    )
    check(
        parse_accept_list("a/b;q=.5")[0].q == 500,
        "a missing whole part still parses the fraction",
    )


# ── Accept (media types) ─────────────────────────────────────────


def case_specificity_outranks_a_higher_q() raises:
    """``text/*`` beats ``*/*`` even when the wildcard is preferred."""
    # Specificity outranks q WITHIN the same wanted type: an exact
    # pattern at q=0.5 must beat type/* at q=1.0.  A mutant ranking
    # type/* as exact ties the ranks and lets the higher q win.
    check(
        media_quality("text/*;q=1.0, text/html;q=0.5", "text/html") == 500,
        "an exact pattern outranks type/* even at a lower q",
    )
    var q = media_quality("text/*;q=0.5, */*;q=1.0", "text/html")
    check(q == 500, "the more specific range decides: got " + String(q))


def case_refused_media_reports_zero() raises:
    """``q=0`` is not a low preference, it is a veto."""
    check(media_quality("", "text/html") == 1000, "no header accepts anything")
    check(media_quality("image/*", "text/html") == 0, " unrelated type → 0")
    check(media_quality("text/html;q=0", "text/html") == 0, "q=0 → 0")


def case_best_match_can_say_no() raises:
    """408-sending nothing will do; the caller needs to know."""
    var available = List[String]()
    available.append("application/json")
    available.append("text/html")
    check(
        best_media_match("image/png", available) == "",
        "nothing acceptable → empty string",
    )
    check(
        best_media_match("*/*", available) == "application/json",
        "a tie goes to the server's own order",
    )
    check(
        best_media_match("text/html", available) == "text/html",
        "the requested one wins when available",
    )


# ── Accept-Encoding ──────────────────────────────────────────────


def case_wildcard_cannot_resurrect_a_refused_encoding() raises:
    """``gzip;q=0, *`` must not answer gzip — it was named and refused."""
    var available = List[String]()
    available.append("gzip")
    available.append("br")
    check(select_encoding("gzip;q=0, *", available) == "br", "falls through to br")
    check(select_encoding("gzip, br", available) == "gzip", "first listed wins")
    check(select_encoding("gzip;q=0", available) == "", "everything refused → identity")
    check(select_encoding("", available) == "", "no header → identity")
    check(select_encoding("identity;q=1", available) == "", "identity → identity")
    var avail_identity = List[String]()
    avail_identity.append("gzip")
    avail_identity.append("identity")
    check(
        select_encoding("identity", avail_identity) == "",
        "an identity answer with identity offered stays identity",
    )


# ── Accept-Language ──────────────────────────────────────────────


def case_language_matching_is_a_prefix_rule() raises:
    """``de`` covers ``de-DE``; the reverse is not true."""
    var available = List[String]()
    available.append("en")
    available.append("de-DE")
    check(best_language_match("de", available) == "de-DE", "a language matches its region")

    var generic = List[String]()
    generic.append("de")
    check(
        best_language_match("de-DE", generic) == "",
        "a region-specific request does not match a generic catalogue",
    )
    check(best_language_match("", available) == "en", "no header → first available")
    check(best_language_match("*", available) == "en", "wildcard → first available")
    check(best_language_match("fr", available) == "", "unknown tag → nothing")


def case_refused_language_is_skipped() raises:
    """``q=0`` removes the tag from consideration, not to the bottom."""
    var available = List[String]()
    available.append("en")
    available.append("fr")
    check(
        best_language_match("fr;q=0, en;q=0.5", available) == "en",
        "the refused tag does not win on position",
    )


# ── Conditional requests ─────────────────────────────────────────


def case_content_etag_is_stable_and_content_derived() raises:
    """Same bytes → same tag; one byte different → different tag."""
    var a = _bytes("hello")
    var b = _bytes("hello")
    var c = _bytes("hellp")
    check(content_etag(a) == content_etag(b), "identical bytes agree")
    check(content_etag(a) != content_etag(c), "different bytes disagree")
    var tag = content_etag(a)
    check(tag.byte_length() == 18, "quoted 16-digit hex: " + tag)
    check(tag.startswith('"') and tag.endswith('"'), "an ETag is quoted")


def case_size_etag_stays_available_for_stat_having_callers() raises:
    """The weak helper still exists for callers that can read mtime."""
    var tag = weak_etag(10, 12345)
    check(tag == 'W/"a-3039"', "size-mtime validator: " + tag)


def case_etag_comparison_is_weak_and_quotes_are_stripped() raises:
    """Revalidation compares validators, not their decoration."""
    check(len(parse_etag_list('W/"abc", "def"')) == 2, "a list has two entries")
    check(String(parse_etag_list('W/"abc"')[0]) == "abc", "W/ and quotes stripped")
    check(etag_matches('"abc"', '"abc"'), "identical validators match")
    check(etag_matches('W/"abc"', '"abc"'), "weak client matches strong server")
    check(etag_matches('"a", "b"', '"b"'), "matches anywhere in the list")
    check(etag_matches("*", '"anything"'), "* matches any representation")
    check(not etag_matches("", '"x"'), "no header → no match")
    check(not etag_matches('"x"', ""), "no validator → no match")
    check(not etag_matches('"x"', '"y"'), "different validators do not match")


# ── Range ────────────────────────────────────────────────────────


def case_range_forms() raises:
    """First N, from N to EOF, and the last-N suffix form."""
    var head = parse_range("bytes=0-99", 200)
    check(head.present and head.satisfiable, "an ordinary range is satisfiable")
    check(head.start == 0 and head.end == 99, "0-99")
    check(head.length() == 100, "100 bytes")

    var tail = parse_range("bytes=100-", 200)
    check(tail.end == 199, "an open range runs to EOF")
    check(tail.length() == 100, "100 bytes to the end")

    var suffix = parse_range("bytes=-10", 200)
    check(suffix.start == 190 and suffix.end == 199, "last ten bytes")

    var last = parse_range("bytes=0-0", 200)
    check(last.length() == 1, "0-0 is one byte, not zero")

    var over = parse_range("bytes=-300", 200)
    check(over.start == 0 and over.end == 199, "a suffix longer than the file is the file")


def case_range_shape_tolerances() raises:
    """Shapes the parser must still accept: uppercase unit, whitespace
    around the spec, and stray characters it must not half-parse."""
    var upper = parse_range("BYTES=0-9", 200)
    check(upper.present and upper.satisfiable, "unit name is case-insensitive")
    check(upper.start == 0 and upper.end == 9, "uppercase unit parses the spec")

    var spaced = parse_range("bytes= 10-19", 200)
    check(spaced.present and spaced.satisfiable, "whitespace around the spec is trimmed")
    check(spaced.start == 10, "the trimmed spec still parses")

    var dashed = parse_range("bytes=1-2-3", 200)
    check(not dashed.present, "a second dash makes the spec garbage, not a prefix slice")

    var tabbed = parse_range("\tbytes=-5", 200)
    check(tabbed.present and tabbed.start == 195, "leading tab is trimmed too")


def case_unsatisfiable_ranges_are_a_416_not_a_short_200() raises:
    """The client asked for bytes that do not exist; say so."""
    var past = parse_range("bytes=250-", 200)
    check(past.present and not past.satisfiable, "past EOF is unsatisfiable")
    check(past.length() == 0, "an unsatisfiable range has no length")

    var inverted = parse_range("bytes=50-20", 200)
    check(inverted.present and not inverted.satisfiable, "N-M with N > M is unsatisfiable")

    var empty = parse_range("bytes=0-", 0)
    check(empty.present and not empty.satisfiable, "a range against an empty file fails")


def case_unsupported_range_shapes_mean_the_whole_thing() raises:
    """Ignoring a Range is legal; half-honouring it is not."""
    check(not parse_range("", 200).present, "no header → whole representation")
    check(not parse_range("items=0-5", 200).present, "other units are ignored")
    check(not parse_range("bytes=0-9,20-29", 200).present, "multi-range is not honoured")
    check(not parse_range("bytes=", 200).present, "an empty spec is ignored")
    check(not parse_range("bytes=abc-def", 200).present, "garbage is ignored")


def case_range_edge_clamps() raises:
    # An explicit end past EOF is clamped, not honoured (the slice
    # would run off the representation) — and suffix "-0" asks for
    # nothing, which RFC 9110 makes unsatisfiable (416), not "all".
    var clamped = parse_range("bytes=0-300", 200)
    check(clamped.present and clamped.satisfiable, "past-EOF end clamps")
    check(clamped.end == 199, "clamped to the last byte, got " + String(clamped.end))
    var zero = parse_range("bytes=-0", 200)
    check(zero.present and not zero.satisfiable, "bytes=-0 is unsatisfiable")
    var zero_last = parse_range("bytes=199-199", 200)
    check(zero_last.length() == 1, "the final byte is addressable")


def case_range_header_values() raises:
    """The ``Content-Range`` strings the answers carry."""
    check(content_range_value(0, 99, 200) == "bytes 0-99/200", "206 value")
    check(unsatisfied_range_value(200) == "bytes */200", "416 value")


# ── negotiate() (the response-builder policy) ────────────────────


def case_negotiate_defaults_to_json() raises:
    """No header, a bare wildcard, or nothing usable → JSON."""
    check(negotiate("") == "application/json", "empty header → json")
    check(negotiate("*/*") == "application/json", "bare wildcard → json")
    check(negotiate("image/png") == "application/json", "nothing usable → json")
    check(negotiate("application/json;q=0") == "application/json", "all refused → json")


def case_negotiate_respects_client_order_on_a_tie() raises:
    """Two equal preferences resolve to whichever was written first."""
    check(negotiate("application/json, text/html") == "application/json", "json first")
    check(negotiate("  text/html ,  application/json  ") == "text/html", "html first, spaced")
    check(negotiate("text/html;q=0.9, application/json;q=1.0") == "application/json", "q decides")
    check(negotiate("application/json;q=0.5, text/html;q=0.9") == "text/html", "q decides again")
    check(negotiate("text/*") == "text/plain", "text/* lands on plain text")
    check(negotiate("text/html;charset=utf-8") == "text/html", "parameters are ignored")


# ── What the server actually answers ─────────────────────────────


comptime FIXTURE_DIR = "/tmp/nova_negotiation_test"
"""Scratch directory the static cases serve from."""

comptime FIXTURE_BODY = "0123456789"
"""Ten bytes whose value makes every offset obvious by eye."""


def _write_fixture() raises:
    """Write the ten-byte file the static cases read."""
    var mkdir = Python.evaluate(
        "lambda p: __import__('os').makedirs(p, exist_ok=True)"
    )
    _ = mkdir(PythonObject(FIXTURE_DIR))
    var write = Python.evaluate("lambda p, c: open(p, 'w').write(c)")
    _ = write(PythonObject(FIXTURE_DIR + "/blob.txt"), PythonObject(FIXTURE_BODY))


def _range(value: String) raises -> HeaderMap:
    """A request carrying only ``Range: value``."""
    var h = HeaderMap()
    h.set("Range", value)
    return h^


def _inm(value: String) raises -> HeaderMap:
    """A request carrying only ``If-None-Match: value``."""
    var h = HeaderMap()
    h.set("If-None-Match", value)
    return h^


def _both(validator: String, range_value: String) raises -> HeaderMap:
    """Both conditional headers at once — the precedence case."""
    var h = HeaderMap()
    h.set("If-None-Match", validator)
    h.set("Range", range_value)
    return h^


def _client() raises -> TestClient:
    """A client whose only feature is one static mount."""
    _write_fixture()
    var app = Nova()
    app.mount_static("/static", StaticFiles(FIXTURE_DIR))
    var client = TestClient.from_app(app)
    return client^


def case_static_advertises_a_validator_and_ranges() raises:
    """Every static response says what it is and what it supports."""
    var client = _client()
    var resp = client.get("/static/blob.txt")
    check(resp.status == 200, "a plain GET is 200")
    check(body_text(resp) == FIXTURE_BODY, "the whole body is served")
    check(String(resp.headers.get("ETag")).byte_length() > 0, "an ETag is attached")
    check(String(resp.headers.get("Accept-Ranges")) == "bytes", "byte ranges advertised")
    check(String(resp.headers.get("Content-Length")) == "10", "Content-Length is the size")


def case_static_answers_304_for_a_matching_validator() raises:
    """A revalidation hit costs no bytes."""
    var client = _client()
    var etag = String(client.get("/static/blob.txt").headers.get("ETag"))
    var resp = client.get("/static/blob.txt", headers=_inm(etag))
    check(resp.status == 304, "matching validator → 304, got " + String(resp.status))
    check(len(resp.body) == 0, "no body travels with a 304")
    check(String(resp.headers.get("ETag")) == etag, "the validator comes back")
    check(
        String(resp.headers.get("Accept-Ranges")) == "bytes",
        "ranges are still advertised on a 304",
    )


def case_star_revalidates_any_representation() raises:
    """``If-None-Match: *`` means "I already have whatever you have"."""
    var client = _client()
    var resp = client.get("/static/blob.txt", headers=_inm("*"))
    check(resp.status == 304, "* matches the existing representation")


def case_unknown_validator_gets_the_full_response() raises:
    """A validator we never issued is a cache miss, not an error."""
    var client = _client()
    var resp = client.get("/static/blob.txt", headers=_inm('"never-issued"'))
    check(resp.status == 200, "unknown validator → 200")
    check(body_text(resp) == FIXTURE_BODY, "and the full body")


def case_static_answers_206_for_one_range() raises:
    """A satisfiable single range is partial content, correctly labelled."""
    var client = _client()
    var etag = String(client.get("/static/blob.txt").headers.get("ETag"))
    var resp = client.get("/static/blob.txt", headers=_range("bytes=0-4"))
    check(resp.status == 206, "a satisfiable range is 206, got " + String(resp.status))
    check(body_text(resp) == "01234", "the requested slice and nothing else")
    check(String(resp.headers.get("Content-Range")) == "bytes 0-4/10", "Content-Range")
    check(String(resp.headers.get("Content-Length")) == "5", "length is the slice")
    check(String(resp.headers.get("ETag")) == etag, "same representation, same ETag")


def case_suffix_range_serves_the_tail() raises:
    """``bytes=-3`` is the last three bytes, wherever they start."""
    var client = _client()
    var resp = client.get("/static/blob.txt", headers=_range("bytes=-3"))
    check(resp.status == 206, "a suffix range is satisfiable")
    check(body_text(resp) == "789", "the tail")
    check(String(resp.headers.get("Content-Range")) == "bytes 7-9/10", "Content-Range")


def case_static_answers_416_past_eof() raises:
    """Bytes that do not exist get 416, never a silently short 200."""
    var client = _client()
    var resp = client.get("/static/blob.txt", headers=_range("bytes=50-60"))
    check(resp.status == 416, "past EOF is 416, got " + String(resp.status))
    check(String(resp.headers.get("Content-Range")) == "bytes */10", "Content-Range says */size")
    check(String(resp.headers.get("Accept-Ranges")) == "bytes", "still advertises bytes")
    check(len(resp.body) == 0, "nothing is served")


def case_range_outranks_revalidation() raises:
    """The 416/206 question is answered before the validator is consulted."""
    var client = _client()
    var etag = String(client.get("/static/blob.txt").headers.get("ETag"))
    var resp = client.get("/static/blob.txt", headers=_both(etag, "bytes=2-4"))
    check(resp.status == 206, "a range request is not answered 304")
    check(body_text(resp) == "234", "the slice is served")


def case_shapes_we_do_not_honour_serve_the_whole_file() raises:
    """Declining a Range is answering 200 — visibly, not quietly."""
    var client = _client()
    var multi = client.get("/static/blob.txt", headers=_range("bytes=0-1,5-6"))
    check(multi.status == 200, "multi-range is served in full")
    check(body_text(multi) == FIXTURE_BODY, "no partial answer slipped out")

    var other = client.get("/static/blob.txt", headers=_range("items=0-1"))
    check(other.status == 200, "other units are ignored")
    check(body_text(other) == FIXTURE_BODY, "and the whole file comes back")


# ── Small helpers ────────────────────────────────────────────────


def _bytes(s: String) -> List[UInt8]:
    """``s`` as a byte list (no UTF-8 surprises: ASCII only here)."""
    var out = List[UInt8]()
    for b in s.as_bytes():
        out.append(b)
    return out^


# ── Runner ───────────────────────────────────────────────────────


def case_ties_and_refusals_across_selectors() raises:
    """Ties keep the first winner; q=0 refuses everywhere.

    Three selectors share one shape: a q > best_q guard. A >= flip
    lets an equal-q LATER item steal the win (the server's order is
    the documented tiebreak), and turns a q=0 refusal into a grant
    when best_q is still 0.
    """
    check(media_quality("text/html;q=0.8, text/html;q=0.4", "text/html") == 800, "a rank tie keeps the first q")
    check(best_media_match("text/html;q=0", ["text/html"]) == "", "a refused-only offer says no")
    check(select_encoding("*;q=0", ["br"]) == "", "a q=0 wildcard refuses")
    check(select_encoding("gzip;q=0", ["gzip"]) == "", "a q=0 named encoding refuses")
    # The wildcard branch assigns available[0] — at a tie the >= flip
    # reassigns the SAME value unless a named match claimed the best
    # first. The named match must come FIRST in header order and must
    # NOT be available[0].
    check(best_language_match("en;q=0.8, *;q=0.8", ["fr", "en"]) == "en", "a wildcard tie does not steal a named win")
    check(best_language_match("fr;q=0.8, en;q=0.8", ["en", "fr"]) == "fr", "a named tie keeps the server's first")


def case_etag_list_drops_empty_quotes() raises:
    """Bare quotes unquote to empty and are dropped.

    The >= 2 bound on the unquote and the > 0 bound on the append
    are a pair: loosening either turns an empty candidate into a
    listed etag that can never match a real representation.
    """
    var c = parse_etag_list('""')
    check(len(c) == 0, "an empty quoted etag is dropped")


def case_epoch_dates_and_precedence_fallthrough() raises:
    """Epoch dates are REAL dates; an absent If-None-Match yields.

    last_modified == 0 and since == 0 are genuine (the epoch is a
    date like any other) - a <= flip on either guard answers
    modified for everything dated at the epoch. And not_modified
    must consult the date axis when If-None-Match is ABSENT, not
    treat empty as always-false.
    """
    check(unmodified_since(0, "Thu, 01 Jan 1970 00:00:01 GMT"), "an epoch Last-Modified is a real date")
    check(unmodified_since(0, "Thu, 01 Jan 1970 00:00:00 GMT"), "an epoch If-Modified-Since is a real date")
    check(
        not_modified(
            "\"x", "", last_modified=0, if_modified_since="Thu, 01 Jan 1970 00:00:01 GMT",
        ),
        "an absent If-None-Match hands over to the date axis",
    )


def case_range_end_is_not_clamped_up() raises:
    """An in-range explicit end is honoured, not clamped to EOF.

    The clamp exists for end > size - 1; flipping it to <= rewrites
    EVERY explicit end to size - 1 and a 0-5 request becomes 0-99.
    """
    var r = parse_range("bytes=0-5", 100)
    check(r.present and r.satisfiable, "0-5 is satisfiable")
    check(r.start == 0 and r.end == 5, "an in-range end is honoured")


def case_zstd_is_lowercased_for_matching() raises:
    """The AVAILABLE side is lowercased before comparison.

    The upper bound of the ASCII range includes Z (90): a < flip
    leaves a trailing capital Z in the lowercased value and the
    client's zstd no longer matches the server's ZSTD.
    """
    check(select_encoding("zstd", ["ZSTD"]) == "ZSTD", "the available side is lowercased for matching")


def case_content_etag_is_16_hex() raises:
    """A 64-bit digest renders as exactly 16 hex digits in quotes.

    The 16-digit walk is a fixed-length contract - a <= flip emits
    a 17th digit and every length-dependent consumer drifts.
    """
    var raw = List[UInt8]()
    raw.append(UInt8(0x68))
    check(content_etag(raw).byte_length() == 18, "a 64-bit digest is 16 hex digits in quotes")

def main() raises:
    case_accept_list_keeps_the_media_and_the_q()
    case_empty_and_blank_entries_vanish()
    case_q_parsing_is_thousandths_and_never_imaginative()
    case_specificity_outranks_a_higher_q()
    case_refused_media_reports_zero()
    case_best_match_can_say_no()
    case_wildcard_cannot_resurrect_a_refused_encoding()
    case_language_matching_is_a_prefix_rule()
    case_refused_language_is_skipped()
    case_content_etag_is_stable_and_content_derived()
    case_size_etag_stays_available_for_stat_having_callers()
    case_etag_comparison_is_weak_and_quotes_are_stripped()
    case_ties_and_refusals_across_selectors()
    case_etag_list_drops_empty_quotes()
    case_epoch_dates_and_precedence_fallthrough()
    case_range_end_is_not_clamped_up()
    case_zstd_is_lowercased_for_matching()
    case_content_etag_is_16_hex()
    case_range_forms()
    case_range_shape_tolerances()
    case_range_edge_clamps()
    case_unsatisfiable_ranges_are_a_416_not_a_short_200()
    case_unsupported_range_shapes_mean_the_whole_thing()
    case_range_header_values()
    case_negotiate_defaults_to_json()
    case_negotiate_respects_client_order_on_a_tie()
    case_static_advertises_a_validator_and_ranges()
    case_static_answers_304_for_a_matching_validator()
    case_star_revalidates_any_representation()
    case_unknown_validator_gets_the_full_response()
    case_static_answers_206_for_one_range()
    case_suffix_range_serves_the_tail()
    case_static_answers_416_past_eof()
    case_range_outranks_revalidation()
    case_shapes_we_do_not_honour_serve_the_whole_file()
    print("=== content negotiation: 27 cases passed ===")
