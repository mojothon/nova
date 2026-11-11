"""``core/rand`` and ``core/uuid`` — the CSPRNG plumbing, previously
compile-only.

Randomness itself cannot be pinned to a value, but everything around
it can: lengths, alphabets, nibble plumbing, the RFC 4122 version and
variant bits, the hyphen layout, and ``constant_time_compare``'s
equality semantics including its length-mismatch handling.

Python's ``uuid`` module is the independent anchor for the wire shape:
it parses the string and reports the version/variant it decoded.
"""

from std.collections import List
from std.python import Python

from nova.core.rand import constant_time_compare, random_bytes, random_hex
from nova.core.uuid import uuid_v4, uuid_v4_hex
from nova.testing.check import check


def _is_lower_hex(s: String) -> Bool:
    var n = s.byte_length()
    var p = s.unsafe_ptr()
    for i in range(n):
        var c = Int(p[unsafe_offset=i])
        var ok = (c >= 48 and c <= 57) or (c >= 97 and c <= 102)
        if not ok:
            return False
    return True


def _byte_at(s: String, pos: Int) -> Int:
    return Int(s.unsafe_ptr()[unsafe_offset=pos])


def case_random_hex_shape() raises:
    """Length is exactly two chars per byte, all lowercase hex."""
    var h = random_hex(32)
    check(h.byte_length() == 64, "32 bytes render as 64 chars, got " + String(h.byte_length()))
    check(_is_lower_hex(h), "the alphabet is 0-9a-f, got: " + h)
    check(random_hex(0).byte_length() == 0, "zero bytes render as the empty string")
    check(random_hex(1).byte_length() == 2, "one byte renders as two chars")


def case_random_hex_uses_the_whole_nibble() raises:
    """Every bit of a byte reaches the output.

    The string interleaves high nibble (even index) and low nibble
    (odd index).  A mask that keeps three bits (``& 0x7``) clamps the
    *low* nibble to 0-7 while the high nibble is untouched — so the
    check must look at the odd indices; 64 low nibbles all <= 7
    cannot happen by chance.
    """
    var h = random_hex(64)
    var high = 0
    var i = 1
    while i < h.byte_length():
        if _byte_at(h, i) > 55:  # '7'
            high += 1
        i += 2
    check(high > 0, "at least one low nibble exceeds 7 in 64 draws")


def case_random_bytes_full_length_and_fresh() raises:
    var a = random_bytes(16)
    check(len(a) == 16, "sixteen bytes asked, sixteen returned")
    var b = random_bytes(16)
    var same = True
    for i in range(16):
        if a[i] != b[i]:
            same = False
    check(not same, "two draws differ")


def case_constant_time_compare_semantics() raises:
    """Equality semantics mirror ``secrets.compare_digest``."""
    check(constant_time_compare("token-abc", "token-abc"), "equal strings compare equal")
    check(
        not constant_time_compare("token-abc", "token-abd"),
        "a last-byte difference is caught",
    )
    check(
        not constant_time_compare("token-abc", "uoken-abc"),
        "a first-byte difference is caught",
    )
    check(
        not constant_time_compare("token", "token-abc"),
        "a shorter prefix does not match",
    )
    check(
        not constant_time_compare("token-abc", "token"),
        "a longer candidate does not match",
    )
    check(constant_time_compare("", ""), "two empty strings are equal")
    check(not constant_time_compare("", "x"), "empty differs from non-empty")


def case_uuid_shape() raises:
    """RFC 4122 4.4 layout: 36 chars, hyphens after groups 8/4/4/4,
    version nibble 4 at index 14, variant nibble 8..b at index 19."""
    var u = uuid_v4()
    check(u.byte_length() == 36, "hyphenated uuid is 36 chars, got " + String(u.byte_length()))
    var hyphens = List[Int]()
    hyphens.append(8)
    hyphens.append(13)
    hyphens.append(18)
    hyphens.append(23)
    for pos in hyphens:
        check(_byte_at(u, pos) == 45, "hyphen at index " + String(pos))  # '-'
    check(_byte_at(u, 14) == 52, "version nibble is '4', got " + String(_byte_at(u, 14)))
    var variant = _byte_at(u, 19)
    check(
        (variant >= 56 and variant <= 57) or (variant >= 97 and variant <= 98),
        "variant nibble is 8..b, got " + String(variant),
    )
    # Every other char is lowercase hex.
    var payload = List[Int]()
    for pos in range(36):
        if pos != 8 and pos != 13 and pos != 18 and pos != 23:
            payload.append(pos)
    var stripped = String()
    for pos in payload:
        stripped += String(u[byte=pos : pos + 1])
    check(_is_lower_hex(stripped), "the payload is lowercase hex: " + stripped)


def case_uuid_parses_as_version_4_in_python() raises:
    """Python's uuid module decodes the same version and variant bits.

    Independent anchor: the string round-trips through ``uuid.UUID``
    and reports version 4 / RFC 4122 variant — shape checks alone
    would accept any hex with the right hyphen layout.
    """
    var py_probe = Python.evaluate(
        "lambda s: (lambda u: str(u.version) + ':' + str(u.variant))"
        "(__import__('uuid').UUID(s))"
    )
    var got = String(py=py_probe(uuid_v4()))
    check(
        got == "4:specified in RFC 4122",
        "python decodes version 4 / RFC 4122, got " + got,
    )


def case_uuid_hex_shape() raises:
    var h = uuid_v4_hex()
    check(h.byte_length() == 32, "hex uuid is 32 chars, got " + String(h.byte_length()))
    check(_is_lower_hex(h), "hex uuid alphabet")
    check(_byte_at(h, 12) == 52, "version nibble is '4'")
    var variant = _byte_at(h, 16)
    check(
        (variant >= 56 and variant <= 57) or (variant >= 97 and variant <= 98),
        "variant nibble is 8..b, got " + String(variant),
    )


def case_uuid_nibble_pairs_and_uniqueness() raises:
    """High and low nibbles travel separately, and draws are unique.

    If the high-nibble shift collapses to ``b[i]`` both chars of a
    byte render identically; sixteen such pairs per uuid over eight
    draws would need 128 coincidences.
    """
    var first = uuid_v4()
    var doubled_all = True
    var pair_starts = List[Int]()
    var cursor = 0
    while cursor < 36:
        if cursor == 8 or cursor == 13 or cursor == 18 or cursor == 23:
            cursor += 1
        else:
            pair_starts.append(cursor)
            cursor += 2
    for _ in range(8):
        var u = uuid_v4()
        check(u != first, "two draws differ")
        for pos in pair_starts:
            if _byte_at(u, pos) != _byte_at(u, pos + 1):
                doubled_all = False
    check(not doubled_all, "at least one byte renders two different nibbles")


def main() raises:
    case_random_hex_shape()
    case_random_hex_uses_the_whole_nibble()
    case_random_bytes_full_length_and_fresh()
    case_constant_time_compare_semantics()
    case_uuid_shape()
    case_uuid_parses_as_version_4_in_python()
    case_uuid_hex_shape()
    case_uuid_nibble_pairs_and_uniqueness()
    print("all rand/uuid cases passed")
