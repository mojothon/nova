"""JSON string escaping — one scanner, one escaper, zero duplicates.

Every hand-built JSON payload in Nova used to carry its own private
escaper. They had drifted: two of the three walked the string a byte at
a time and rebuilt it with ``chr(byte)``, which re-encodes any non-ASCII
byte as a Latin-1 code point — ``café`` came back out as ``cafÃ©``. Same
input, three answers, one of them wrong in a way that only shows up with
non-ASCII text in an error message or a JWT claim.

This module is the single implementation. Two ideas carry over from
gld-json's ``scan_plain_string``:

1. **Scan wide, copy wide.** A vector scan finds the first byte that
   needs escaping; everything before it is copied in one slice. Strings
   with nothing to escape — the overwhelming majority — cost one scan
   and one copy, with no per-byte branch.
2. **Decide whether a UTF-8 walk is needed, don't assume it.** For a
   Mojo ``String`` the answer is *no*: the type guarantees valid UTF-8,
   so bytes ≥ 0x80 are copied verbatim. For raw bytes
   (:func:`json_escape_bytes`) it is *maybe*, and the scan says which.

What this deliberately does not do: escape ``/``, escape non-ASCII as
``\\uXXXX``, or touch bytes ≥ 0x7F in any way. All three are legal JSON
and all three make output harder to read for no benefit.
"""

from std.collections import List


comptime _SCAN_WIDTH = 32
"""Bytes examined per vector load (4× a 64-bit register)."""

comptime _QUOTE = 0x22
comptime _BACKSLASH = 0x5C
comptime _CONTROL_LIMIT = 0x20
comptime _ASCII_LIMIT = 0x80


# ── Scanner ──────────────────────────────────────────────────────


def scan_plain_string(s: String) -> Int:
    """Byte offset of the first byte that must be escaped.

    Looks for ``"`` (0x22), ``\\`` (0x5C) and control bytes below 0x20.
    Returns ``s.byte_length()`` when the whole string is plain, so the
    caller can test ``first == len`` instead of comparing against -1.

    Returning an *offset* rather than a Bool is the point: the escaper
    copies ``[0, offset)`` in one slice, so the common case never enters
    a per-byte loop at all.
    """
    var n = s.byte_length()
    var p = s.unsafe_ptr()
    var limit = SIMD[DType.uint8, _SCAN_WIDTH](_CONTROL_LIMIT)
    var quote = SIMD[DType.uint8, _SCAN_WIDTH](_QUOTE)
    var slash = SIMD[DType.uint8, _SCAN_WIDTH](_BACKSLASH)
    var i = 0
    while i + _SCAN_WIDTH <= n:
        var v = p.unsafe_load[width=_SCAN_WIDTH](i)
        var bad = v.lt(limit) | v.eq(quote) | v.eq(slash)
        for k in range(_SCAN_WIDTH):
            if bad[k]:
                return i + k
        i += _SCAN_WIDTH
    while i < n:
        var b = Int(p[unsafe_offset=i])
        if b < _CONTROL_LIMIT or b == _QUOTE or b == _BACKSLASH:
            return i
        i += 1
    return n


def scan_plain_bytes(buf: List[UInt8]) -> Int:
    """Same scan as :func:`scan_plain_string`, over raw bytes.

    Stops at the first byte ≥ 0x80 as well: from there on the caller has
    to walk the UTF-8 to know whether the bytes are even valid.
    """
    var n = len(buf)
    var p = buf.unsafe_ptr()
    var limit = SIMD[DType.uint8, _SCAN_WIDTH](_CONTROL_LIMIT)
    var quote = SIMD[DType.uint8, _SCAN_WIDTH](_QUOTE)
    var slash = SIMD[DType.uint8, _SCAN_WIDTH](_BACKSLASH)
    var high = SIMD[DType.uint8, _SCAN_WIDTH](_ASCII_LIMIT)
    var i = 0
    while i + _SCAN_WIDTH <= n:
        var v = p.unsafe_load[width=_SCAN_WIDTH](i)
        var bad = v.lt(limit) | v.eq(quote) | v.eq(slash) | v.ge(high)
        for k in range(_SCAN_WIDTH):
            if bad[k]:
                return i + k
        i += _SCAN_WIDTH
    while i < n:
        var b = Int(p[unsafe_offset=i])
        if b < _CONTROL_LIMIT or b >= _ASCII_LIMIT or b == _QUOTE or b == _BACKSLASH:
            return i
        i += 1
    return n


def needs_escape(s: String) -> Bool:
    """Whether :func:`json_escape` would change ``s`` at all."""
    return scan_plain_string(s) < s.byte_length()


# ── Escaper ──────────────────────────────────────────────────────


def json_escape(s: String) -> String:
    """Escape ``s`` for use inside a JSON string literal.

    The result has **no surrounding quotes** — callers add them, which
    is what lets the same function serve both ``"key": "value"``
    positions and pre-quoted fragments.

    Multi-byte UTF-8 is preserved byte for byte. It is never rebuilt
    from ``chr(b)``: that turns byte 0xC3 into code point U+00C3 and
    writes it back out as two bytes, which is how ``é`` becomes ``Ã©``.
    """
    var n = s.byte_length()
    if n == 0:
        return String("")

    var first = scan_plain_string(s)
    if first == n:
        # Nothing to escape: one slice, no per-byte work.
        return String(s[byte=0:n])

    var out = String(capacity_bytes=n + 16)
    out += s[byte=0:first]
    var i = first
    var run_start = first
    while i < n:
        var b = Int(s.unsafe_ptr()[unsafe_offset=i])
        if b >= _CONTROL_LIMIT and b != _QUOTE and b != _BACKSLASH:
            i += 1
            continue
        # Flush the plain run before this byte — verbatim, wide.
        if run_start < i:
            out += s[byte=run_start:i]
        if b == _QUOTE:
            out += '\\"'
        elif b == _BACKSLASH:
            out += "\\\\"
        elif b == 0x08:
            out += "\\b"
        elif b == 0x09:
            out += "\\t"
        elif b == 0x0A:
            out += "\\n"
        elif b == 0x0C:
            out += "\\f"
        elif b == 0x0D:
            out += "\\r"
        else:
            out += "\\u00"
            out += _hex_digit(b >> 4)
            out += _hex_digit(b & 0xF)
        run_start = i + 1
        i += 1
    if run_start < n:
        out += s[byte=run_start:n]
    return out^


def json_escape_bytes(buf: List[UInt8]) raises -> String:
    """Escape raw bytes, replacing invalid UTF-8 with U+FFFD.

    Where :func:`json_escape` can trust the ``String`` invariant, this
    cannot: bytes arrive from sockets and files. Anything ≥ 0x80
    triggers a UTF-8 walk that validates each sequence; malformed bytes
    become U+FFFD rather than being copied into a JSON document that
    downstream parsers will reject (or, worse, truncate).
    """
    var n = len(buf)
    if n == 0:
        return String("")

    var first = scan_plain_bytes(buf)
    if first == n:
        return json_escape(_bytes_to_text(buf, 0, n))

    var out = String(capacity_bytes=n + 16)
    var i = 0
    while i < n:
        var b = Int(buf[i])
        if b < _ASCII_LIMIT:
            out += _escape_ascii(b)
            i += 1
            continue
        var width = _utf8_sequence_width(b)
        if width > 1 and _utf8_sequence_ok(buf, i, width):
            out += _bytes_to_text(buf, i, i + width)
            i += width
            continue
        # Invalid byte: one U+FFFD, then resume at the next byte (which
        # may itself start a valid sequence).
        out += _REPLACEMENT
        i += 1
    return out^


comptime _REPLACEMENT = "�"
"""U+FFFD — what a byte that is not UTF-8 becomes."""


def _escape_ascii(b: Int) -> String:
    """JSON rendering of one ASCII byte (already known to be < 0x80)."""
    if b == _QUOTE:
        return String('\\"')
    if b == _BACKSLASH:
        return String("\\\\")
    if b == 0x08:
        return String("\\b")
    if b == 0x09:
        return String("\\t")
    if b == 0x0A:
        return String("\\n")
    if b == 0x0C:
        return String("\\f")
    if b == 0x0D:
        return String("\\r")
    if b < _CONTROL_LIMIT:
        var out = String(capacity_bytes=6)
        out += "\\u00"
        out += _hex_digit(b >> 4)
        out += _hex_digit(b & 0xF)
        return out^
    return String(chr(b))


def _hex_digit(v: Int) -> String:
    """One lowercase hex digit."""
    var hex_chars = String("0123456789abcdef")
    return String(hex_chars[byte=v : v + 1])


def _bytes_to_text(buf: List[UInt8], start: Int, end: Int) raises -> String:
    """Bytes ``[start, end)`` as text (caller guarantees valid UTF-8)."""
    var part = List[UInt8]()
    for i in range(start, end):
        part.append(buf[i])
    return String(unsafe_from_utf8=Span[UInt8, _](part))


def _utf8_sequence_width(b: Int) -> Int:
    """Expected length of the UTF-8 sequence starting with byte ``b``."""
    if b >= 0xC2 and b <= 0xDF:
        return 2
    if b >= 0xE0 and b <= 0xEF:
        return 3
    if b >= 0xF0 and b <= 0xF4:
        return 4
    return 1  # continuation byte, 0xC0/0xC1 overlong, or 0xF5+ — invalid


def _utf8_sequence_ok(buf: List[UInt8], start: Int, width: Int) -> Bool:
    """Whether ``buf[start:start+width]`` is a well-formed UTF-8 sequence.

    Rejects truncated sequences, overlong encodings (0xC0/0xC1 are
    already rejected by :func:`_utf8_sequence_width`), UTF-16 surrogate
    halves (U+D800–DFFF, which JSON consumers must not see) and
    anything above U+10FFFF.
    """
    var n = len(buf)
    if start + width > n:
        return False
    var first = Int(buf[start])
    for i in range(start + 1, start + width):
        var b = Int(buf[i])
        if b < 0x80 or b > 0xBF:
            return False
    if first == 0xE0 and Int(buf[start + 1]) < 0xA0:
        return False  # overlong 3-byte
    if first == 0xED and Int(buf[start + 1]) >= 0xA0:
        return False  # surrogate half
    if first == 0xF0 and Int(buf[start + 1]) < 0x90:
        return False  # overlong 4-byte
    if first == 0xF4 and Int(buf[start + 1]) >= 0x90:
        return False  # above U+10FFFF
    return True
