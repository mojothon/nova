"""``security/sha512`` — the from-scratch SHA-512, previously
compile-only.

Same discipline as the SHA-256 suite: published NIST vectors plus a
full length sweep against Python's ``hashlib``.  SHA-512 pads to
112 mod 128 and carries a 16-byte length field whose high eight bytes
are written literally (a shift of 64 or more wraps in Mojo), so the
sweep covers 111/112/113 and 127/128/129 as well as the two-block
boundary at 239/240.
"""

from std.collections import List
from std.python import Python

from nova.security.sha512 import _rotr, sha512, sha512_hex
from nova.testing.check import check


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _hashlib_hex(data: String) raises -> String:
    var hfn = Python.evaluate(
        "lambda s: __import__('hashlib').sha512(s.encode()).hexdigest()"
    )
    return String(py=hfn(data))


def case_published_vectors() raises:
    """NIST FIPS 180-4 vectors, byte for byte."""
    check(
        sha512_hex(_bytes_of(""))
        == "cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce"
        + "47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e",
        "the empty-message digest",
    )
    check(
        sha512_hex(_bytes_of("abc"))
        == "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a"
        + "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f",
        "the abc vector",
    )


def case_padding_boundaries_match_hashlib() raises:
    """Lengths 0..250 against hashlib.

    111 bytes still fit the ``0x80`` plus the 16-byte length in one
    block; 112 do not, 127 complete a block, 128 start a new one, and
    239/240 straddle the two-block edge.
    """
    for n in range(0, 251):
        var text = String()
        for j in range(n):
            text += "a"
        var expected = _hashlib_hex(text)
        var got = sha512_hex(_bytes_of(text))
        check(got == expected, "length " + String(n) + " must match hashlib")


def case_digest_is_sixty_four_bytes() raises:
    var d = sha512(_bytes_of("abc"))
    check(len(d) == 64, "the digest is 64 bytes, got " + String(len(d)))
    check(Int(d[0]) == 0xdd, "the digest starts big-endian: 0xdd")
    check(Int(d[63]) == 0x9f, "and ends on 0x9f")


def case_hex_is_lowercase_and_matches_bytes() raises:
    var hex = sha512_hex(_bytes_of("abc"))
    check(
        hex.byte_length() == 128,
        "128 hex chars, got " + String(hex.byte_length()),
    )
    var lower = True
    for i in range(hex.byte_length()):
        var c = Int(hex.unsafe_ptr()[unsafe_offset=i])
        if not ((c >= 48 and c <= 57) or (c >= 97 and c <= 102)):
            lower = False
    check(lower, "the alphabet is 0-9a-f")
    var d = sha512(_bytes_of("abc"))
    var rebuilt = String()
    var table = String("0123456789abcdef")
    for i in range(64):
        rebuilt += String(table[byte=Int(d[i] >> 4)])
        rebuilt += String(table[byte=Int(d[i] & 0x0F)])
    check(rebuilt == hex, "hex renders the byte digest, not something else")


def case_rotr_rotates_right_in_sixty_four_bits() raises:
    check(
        _rotr(UInt64(1), 1) == UInt64(0x8000000000000000),
        "1 rotated right one bit wraps to the top of the word",
    )
    check(
        _rotr(UInt64(0x8000000000000000), 1) == UInt64(0x4000000000000000),
        "the top bit walks down",
    )
    check(_rotr(UInt64(0x123456789abcdef0), 0) == UInt64(0x123456789abcdef0), "zero rotation is identity")
    check(_rotr(UInt64(0x123456789abcdef0), 64) == UInt64(0x123456789abcdef0), "a full turn is identity")


def main() raises:
    case_published_vectors()
    case_padding_boundaries_match_hashlib()
    case_digest_is_sixty_four_bytes()
    case_hex_is_lowercase_and_matches_bytes()
    case_rotr_rotates_right_in_sixty_four_bits()
    print("all sha512 cases passed")
