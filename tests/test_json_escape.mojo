"""JSON escaping — one escaper, correct for every input class.

Nova used to carry three private escapers (``recovery._escape_json``,
``jwt._json_escape``, ``llm.provider.wire._json_escape``). Two of them
rebuilt the string a byte at a time with ``chr(byte)``, which turns
byte 0xC3 into code point U+00C3 and writes it back out as two bytes:
``café`` reached the client as ``cafÃ©``, and a JWT ``sub`` claim was
signed with one value and carried another. This suite exists so that
class of bug cannot come back quietly.

Every case that produces a document goes through a **real parser**
(``json.loads``), because a hand-rolled escaper can produce output that
looks right in a substring assertion and is still not JSON.
"""

from std.collections import List

from json import loads

from nova.core.json_escape import (
    json_escape,
    json_escape_bytes,
    needs_escape,
    scan_plain_bytes,
    scan_plain_string,
)
from nova.middlewares.recovery import _escape_json
from nova.security.jwt import _json_escape as _jwt_escape
from nova.security.jwt import jwt_create, jwt_verify
from nova.llm.provider.wire import _json_escape as _wire_escape
from nova.testing.check import check


# ── Corpus ───────────────────────────────────────────────────────


def _inputs() raises -> List[String]:
    """Strings that have historically broken hand-rolled escapers."""
    var xs = List[String]()
    xs.append(String(""))
    xs.append(String("plain"))
    xs.append('say "hi"')
    xs.append("back\\slash")
    xs.append("both \" and \\ together")
    xs.append("line\nbreak")
    xs.append("cr\rreturn")
    xs.append("tab\there")
    xs.append(String(chr(8)) + "backspace")
    xs.append(String(chr(12)) + "formfeed")
    xs.append(String(chr(1)) + "control")
    xs.append(String(chr(31)) + "unit-separator")
    xs.append("café")
    xs.append("张三")
    xs.append("🚀 rocket")
    xs.append('café "引\\用" \n mixed 🚀')
    xs.append("slash / not escaped")
    xs.append(String(chr(127)) + "del-stays-literal")
    xs.append('1","role":"admin')
    xs.append('ends with backslash \\')
    return xs^


# ── Fast path ────────────────────────────────────────────────────


def case_plain_strings_pass_through() raises:
    """Nothing to escape means the string comes back byte-identical."""
    var long = String("the quick brown fox jumps over the lazy dog, repeatedly")
    check(json_escape(long) == long, "an ASCII string is returned unchanged")
    check(
        json_escape("café") == "café",
        "non-ASCII with nothing to escape is returned unchanged",
    )
    check(json_escape(String("")) == String(""), "the empty string stays empty")
    check(not needs_escape(long), "needs_escape is false for plain text")
    check(needs_escape("a\nb"), "needs_escape is true when a special is present")


# ── Escape set ───────────────────────────────────────────────────


def case_each_special_is_escaped() raises:
    """The eight escapes JSON defines, and nothing beyond them."""
    check(json_escape('"') == '\\"', "quote becomes backslash-quote")
    check(json_escape("\\") == "\\\\", "backslash becomes two backslashes")
    check(json_escape("\n") == "\\n", "newline becomes backslash-n")
    check(json_escape("\r") == "\\r", "carriage return becomes backslash-r")
    check(json_escape("\t") == "\\t", "tab becomes backslash-t")
    check(json_escape(String(chr(8))) == "\\b", "backspace becomes backslash-b")
    check(json_escape(String(chr(12))) == "\\f", "form feed becomes backslash-f")
    check(json_escape(String(chr(1))) == "\\u0001", "control becomes \\u0001")
    check(json_escape(String(chr(31))) == "\\u001f", "0x1f becomes \\u001f")


def case_legal_json_is_left_alone() raises:
    """Over-escaping is its own bug: it changes readable output."""
    check(json_escape("/") == "/", "solidus is not escaped")
    check(
        json_escape(String(chr(127))) == String(chr(127)),
        "DEL is legal JSON and stays literal",
    )
    check(json_escape("café") == "café", "non-ASCII is not \\u-escaped")


# ── The regression this module exists for ────────────────────────


def case_non_ascii_survives_byte_exact() raises:
    """Multi-byte UTF-8 is copied, never rebuilt from ``chr(byte)``.

    Rebuilding byte-by-byte is the double-encoding bug: 0xC3 0xA9 is
    read as two Latin-1 code points and re-emitted as four bytes.
    """
    check(json_escape("café") == "café", "2-byte sequence survives")
    check(json_escape("张三") == "张三", "3-byte sequence survives")
    check(json_escape("🚀") == "🚀", "4-byte sequence survives")
    check(
        json_escape('café "引\\用" \n mixed 🚀') == 'café \\"引\\\\用\\" \\n mixed 🚀',
        "escapes and multi-byte text in one string",
    )


# ── Real-parser gate ─────────────────────────────────────────────


def case_documents_parse_as_json() raises:
    """Every escaped value round-trips through ``json.loads``.

    Substring assertions cannot see a document that fails to parse;
    only a real parser can.
    """
    var xs = _inputs()
    for i in range(len(xs)):
        var original = String(xs[i])
        var doc = '{"d":"' + json_escape(original) + '"}'
        var parsed = loads(doc)
        check(
            parsed["d"].string_value() == original,
            "round-trips through json.loads: " + String(i),
        )


def case_injection_cannot_break_out() raises:
    """A crafted value stays one string — it never becomes two keys."""
    var evil = '1","role":"admin'
    var doc = '{"sub":"' + json_escape(evil) + '","role":"user"}'
    var parsed = loads(doc)
    check(parsed["sub"].string_value() == evil, "the injected text stays literal")
    check(parsed["role"].string_value() == "user", "role cannot be smuggled")


def case_escaped_fragments_inside_a_document() raises:
    """The escaper is also used mid-document (LLM payloads, SSE frames)."""
    var content = 'He said "hi"\nnext line 🚀'
    var frame = String('data: {"content":"') + json_escape(content) + String('"}\n\n')
    var body = String(frame)
    var first = body.find("\n\n")
    check(first > 0, "the SSE terminator is still findable")
    var payload = String(body[byte=6:first])
    var parsed = loads(payload)
    check(parsed["content"].string_value() == content, "frame payload parses")


# ── Scanner ──────────────────────────────────────────────────────


def case_scan_finds_the_first_special() raises:
    """Offsets must be exact — the escaper copies up to them verbatim."""
    check(scan_plain_string("abcdef") == 6, "no special: offset is the length")
    check(scan_plain_string('ab"cd') == 2, "quote found at offset 2")
    check(scan_plain_string("ab\\cd") == 2, "backslash found at offset 2")
    check(scan_plain_string("ab\ncd") == 2, "control found at offset 2")


def case_scan_crosses_the_vector_boundary() raises:
    """A special past one SIMD window must still be found.

    The wide loop and the byte-at-a-time tail are different code paths;
    a special at offset 40 exercises both.
    """
    var s = String("0123456789012345678901234567890123456789\"tail")
    check(scan_plain_string(s) == 40, "special past the 32-byte window is found")
    check(scan_plain_string(s) < s.byte_length(), "and reported as needing escape")
    check(json_escape(s) == String(s[byte=0:40]) + '\\"tail', "escape happens there")


# ── Raw bytes ────────────────────────────────────────────────────


def _append(mut buf: List[UInt8], b: Int) raises:
    """Append one byte to ``buf`` (``out`` is a Mojo keyword)."""
    buf.append(UInt8(b))


def case_valid_utf8_bytes_pass_through() raises:
    """Bytes that are already UTF-8 come out as the same text."""
    var raw = List[UInt8]()
    _append(raw, 0x63)
    _append(raw, 0x61)
    _append(raw, 0x66)
    _append(raw, 0xC3)
    _append(raw, 0xA9)
    check(json_escape_bytes(raw) == "café", "valid multi-byte bytes survive")


def case_invalid_utf8_becomes_replacement() raises:
    """A byte that is not UTF-8 must not reach a JSON document.

    Copied verbatim it produces a document that either fails to parse
    or is silently truncated by the consumer — the replacement
    character says "something was here" instead.
    """
    var raw = List[UInt8]()
    _append(raw, 0x61)
    _append(raw, 0xFF)
    _append(raw, 0x62)
    check(
        json_escape_bytes(raw) == "a" + String(chr(0xFFFD)) + "b",
        "a lone 0xFF becomes U+FFFD",
    )

    var truncated = List[UInt8]()
    _append(truncated, 0xC3)  # starts a 2-byte sequence, then ends
    check(
        json_escape_bytes(truncated) == String(chr(0xFFFD)),
        "a truncated sequence becomes U+FFFD",
    )


def _check_rejected(var raw: List[UInt8], label: String) raises:
    """Assert ``raw`` yields a document with U+FFFD and nothing raw."""
    var escaped = json_escape_bytes(raw)
    check(
        escaped.find(String(chr(0xFFFD))) >= 0,
        label + ": invalid bytes become U+FFFD",
    )
    var doc = '{"d":"' + escaped + '"}'
    var parsed = loads(doc)
    check(
        parsed["d"].string_value().find(String(chr(0xFFFD))) >= 0,
        label + ": the replacement survives a real parser",
    )


def case_rejected_forms_stay_out_of_the_document() raises:
    """Surrogate halves, overlongs, out-of-range: all become U+FFFD.

    These are the inputs lenient decoders accept and strict ones
    reject, which is how the same bytes parse differently on two
    machines. The exact count of replacement characters follows from
    "one per byte that cannot start a valid sequence", so these
    assertions check the properties that matter — a replacement is
    present, and the document still parses.
    """
    var surrogate = List[UInt8]()
    _append(surrogate, 0xED)
    _append(surrogate, 0xA0)
    _append(surrogate, 0x80)  # U+D800
    _check_rejected(surrogate^, "surrogate half")

    var overlong = List[UInt8]()
    _append(overlong, 0xC0)
    _append(overlong, 0xAF)  # overlong "/"
    _check_rejected(overlong^, "overlong")

    var too_big = List[UInt8]()
    _append(too_big, 0xF5)
    _append(too_big, 0x80)
    _append(too_big, 0x80)
    _append(too_big, 0x80)  # > U+10FFFF
    _check_rejected(too_big^, "above U+10FFFF")


def case_escaped_bytes_still_parse() raises:
    """The byte path has to clear the same real-parser gate."""
    var raw = List[UInt8]()
    raw.append(UInt8(0x61))
    raw.append(UInt8(0x22))
    raw.append(UInt8(0xE5))
    raw.append(UInt8(0xBC))
    raw.append(UInt8(0xA0))
    var doc = '{"d":"' + json_escape_bytes(raw) + '"}'
    var parsed = loads(doc)
    check(parsed["d"].string_value() == 'a"张', "byte-escaped document parses")


# ── One implementation, three call sites ─────────────────────────


def case_all_call_sites_agree() raises:
    """The three call sites render the same string now.

    They used to be three separate implementations. If one of them
    grows a private copy again, this fails on the first non-ASCII
    input rather than in production.
    """
    var xs = _inputs()
    for i in range(len(xs)):
        var s = String(xs[i])
        var want = json_escape(s)
        check(_escape_json(s) == want, "recovery agrees: " + String(i))
        check(_jwt_escape(s) == want, "jwt agrees: " + String(i))
        check(_wire_escape(s) == want, "llm wire agrees: " + String(i))


def case_jwt_non_ascii_claim_roundtrips() raises:
    """End-to-end: a non-ASCII claim comes back as it went in.

    This is the bug the module was written for, seen from outside: the
    old escaper signed ``张三`` and delivered ``å¼ ä¸``.
    """
    var secret = "escape-test-secret-key-32-bytes!!"
    var sub = "张三"
    var email = "café@example.com"
    var token = jwt_create(secret, sub, "user", email, 3600)
    var claims = jwt_verify(secret, token)
    check(String(claims["sub"]) == sub, "non-ASCII sub round-trips byte-exact")
    check(String(claims["email"]) == email, "non-ASCII email round-trips byte-exact")
    check(String(claims["role"]) == "user", "role preserved")


def _plain_bytes(n: Int, special_at: Int = -1, special: Int = 0x22) raises -> List[UInt8]:
    """``n`` plain 'a'.. bytes with (optionally) one special byte."""
    var buf = List[UInt8]()
    for i in range(n):
        buf.append(UInt8(0x61 + (i % 26)))
    if special_at >= 0:
        buf[special_at] = UInt8(special)
    return buf^


def case_scan_plain_bytes_offsets() raises:
    """``scan_plain_bytes`` had NO direct witness.

    Its sibling ``scan_plain_string`` was pinned (offset exactness, the
    32-byte window), but the bytes variant — the one raw-socket and
    fuzz-adjacent callers reach — shares neither source nor the same
    rule set: it ALSO stops at the first byte >= 0x80, which the string
    variant deliberately does not (a String is trusted UTF-8).  The
    wide-window loop, the exact window boundary (offset 32) and the
    byte-at-a-time tail are three different code paths.
    """
    # Plain runs report the full length, in and past the window.
    check(scan_plain_bytes(_plain_bytes(40)) == 40, "40 plain bytes -> 40")
    check(scan_plain_bytes(_plain_bytes(32)) == 32, "exactly one window -> 32")

    # Specials in the wide loop: first byte, mid-window, and the exact
    # window boundary (the first byte of the SECOND load).
    check(scan_plain_bytes(_plain_bytes(40, 0)) == 0, "quote at offset 0")
    check(scan_plain_bytes(_plain_bytes(40, 3)) == 3, "quote at offset 3")
    check(
        scan_plain_bytes(_plain_bytes(40, 32)) == 32,
        "quote at the exact window boundary",
    )
    # Special in the tail loop (past all windows).
    check(scan_plain_bytes(_plain_bytes(40, 35)) == 35, "quote in the tail")
    # Backslash and a control byte are specials too.
    check(
        scan_plain_bytes(_plain_bytes(40, 7, 0x5C)) == 7, "backslash is special"
    )
    check(
        scan_plain_bytes(_plain_bytes(40, 9, 0x01)) == 9, "a control byte is special"
    )

    # A space is NOT special anywhere (0x20 is above the control limit).
    check(scan_plain_bytes(_plain_bytes(40, 35, 0x20)) == 40, "a space stays plain")

    # The asymmetry: raw bytes stop at the first >= 0x80 (the caller
    # must walk UTF-8 from there), a String does not (trusted UTF-8).
    check(
        scan_plain_bytes(_plain_bytes(40, 5, 0x80)) == 5,
        "a high byte stops the byte scan",
    )
    check(
        scan_plain_bytes(_plain_bytes(45, 41, 0x80)) == 41,
        "a high byte stops the tail scan too",
    )
    check(
        scan_plain_string("caf\u00e9 1234") == 10,
        "the string scan trusts UTF-8: high bytes are not specials",
    )

    # And the string scan's SIMD path: a quote inside the first window
    # of a 40-byte string (the existing pin only had a short string).
    var long = String("01234\"6789012345678901234567890123456789")
    check(scan_plain_string(long) == 5, "a quote inside the window is found")
    print("[OK] case_scan_plain_bytes_offsets")


def _u(cp: Int) -> String:
    """The UTF-8 text of one codepoint."""
    return String(chr(cp))


def case_utf8_dispatch_and_validation_edges() raises:
    """Every width-dispatch and sequence-validation boundary.

    The lead-byte dispatch (C2..DF / E0..EF / F0..F4) and the
    continuation/overlong/range checks each have an exact edge;
    a flipped bound must move a REAL byte across it. The killers:
    the highest valid lead of each width, the first legal value of
    each overlong-checked band, the first out-of-range sequence,
    the lone continuation byte, and the lone 0x80 lead (which
    distinguishes the ASCII-limit flip from the UTF-8 path).
    """
    check(json_escape_bytes(_b([0xDF, 0xBF])) == _u(0x7FF), "U+07FF (DF BF) passes")
    check(json_escape_bytes(_b([0xEF, 0xBF, 0xBF])) == _u(0xFFFF), "U+FFFF passes")
    check(
        json_escape_bytes(_b([0xF4, 0x8F, 0xBF, 0xBF])) == _u(0x10FFFF),
        "U+10FFFF passes",
    )
    check(json_escape_bytes(_b([0xC2, 0x80])) == _u(0x80), "U+0080 (C2 80) passes")
    check(
        json_escape_bytes(_b([0xE0, 0xA0, 0x80])) == _u(0x800),
        "U+0800 (E0 A0 80) passes — the first non-overlong 3-byte",
    )
    check(
        json_escape_bytes(_b([0xF0, 0x90, 0x80, 0x80])) == _u(0x10000),
        "U+10000 (F0 90 80 80) passes — the first non-overlong 4-byte",
    )
    check(
        json_escape_bytes(_b([0xF4, 0x90, 0x80, 0x80])) == _u(0xFFFD) * 4,
        "the first sequence above U+10FFFF is replaced",
    )
    check(
        json_escape_bytes(_b([0xE0, 0x9F, 0xBF])) == _u(0xFFFD) * 3,
        "an overlong 3-byte encoding is replaced",
    )
    check(
        json_escape_bytes(_b([0xF0, 0x8F, 0xBF, 0xBF])) == _u(0xFFFD) * 4,
        "an overlong 4-byte encoding is replaced",
    )
    # NOTE: an invalid sequence degrades PER BYTE (documented:
    # "one U+FFFD, then resume at the next byte"), so a rejected
    # N-byte sequence renders as N replacement characters — not one.
    check(json_escape_bytes(_b([0x80])) == _u(0xFFFD), "a lone 0x80 is replaced")
    # A lone space/DEL string is ALL-plain: scan_plain_bytes sees no
    # special byte and routes to the String fast path, never reaching
    # the byte loop / _escape_ascii. A quote forces the byte loop.
    check(
        json_escape_bytes(_b([0x22, 0x20])) == "\\\" ", "a space stays verbatim",
    )
    check(
        json_escape_bytes(_b([0x22, 0x7F])) == "\\\"" + String(chr(127)), "DEL stays literal",
    )

def _b(xs: List[Int]) -> List[UInt8]:
    """Int literals to a byte list."""
    var out = List[UInt8]()
    for x in xs:
        out.append(UInt8(x))
    return out^

def main() raises:
    """Run every escaping case."""
    print("[nova.core] json escape")
    case_plain_strings_pass_through()
    case_each_special_is_escaped()
    case_legal_json_is_left_alone()
    case_non_ascii_survives_byte_exact()
    case_documents_parse_as_json()
    case_injection_cannot_break_out()
    case_escaped_fragments_inside_a_document()
    case_scan_finds_the_first_special()
    case_scan_plain_bytes_offsets()
    case_scan_crosses_the_vector_boundary()
    case_utf8_dispatch_and_validation_edges()
    case_valid_utf8_bytes_pass_through()
    case_invalid_utf8_becomes_replacement()
    case_rejected_forms_stay_out_of_the_document()
    case_escaped_bytes_still_parse()
    case_all_call_sites_agree()
    case_jwt_non_ascii_claim_roundtrips()
    print("PASS: json escape")
