"""``security/sha256`` — the from-scratch SHA-256, previously
compile-only.

Digests cannot be reasoned about by re-reading the implementation, so
every expectation here is either a published NIST/RFC 6234 vector or
comes from Python's ``hashlib`` (an independent implementation).

The boundary lengths matter most: 55/56/57 straddle the "0x80 plus
length fits in one block or needs a second" edge, and 63/64/65 straddle
block completion — exactly where padding bugs hide.
"""

from std.collections import List
from std.python import Python

from nova.security.sha256 import _rotr, sha256, sha256_hex
from nova.testing.check import check


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _hashlib_hex(data: String) raises -> String:
    var hfn = Python.evaluate(
        "lambda s: __import__('hashlib').sha256(s.encode()).hexdigest()"
    )
    return String(py=hfn(data))


def case_published_vectors() raises:
    """NIST FIPS 180-4 / RFC 6234 test vectors, byte for byte."""
    check(
        sha256_hex(_bytes_of(""))
        == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        "the empty-message digest",
    )
    check(
        sha256_hex(_bytes_of("abc"))
        == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        "the abc vector",
    )
    check(
        sha256_hex(
            _bytes_of(
                "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"
            )
        )
        == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
        "the 56-byte vector (forces a second padding block)",
    )


def case_padding_boundaries_match_hashlib() raises:
    """Lengths around 55/56 and 63/64, against hashlib.

    55 bytes fit the 0x80 + length in one block; 56 do not (the length
    needs a second block), 64 completes a block exactly, 65 starts a new
    one.  A padding loop that stops at the wrong remainder breaks
    exactly here and nowhere else.
    """
    var lengths = List[Int]()
    for n in range(0, 130):
        lengths.append(n)
    for n in lengths:
        var text = String()
        for _ in range(n):
            text += "a"
        var expected = _hashlib_hex(text)
        var got = sha256_hex(_bytes_of(text))
        check(
            got == expected,
            "length " + String(n) + " must match hashlib",
        )


def case_digest_is_thirty_two_bytes() raises:
    var d = sha256(_bytes_of("abc"))
    check(len(d) == 32, "the digest is 32 bytes, got " + String(len(d)))
    check(Int(d[0]) == 0xba, "the digest starts big-endian: 0xba")
    check(Int(d[31]) == 0xad, "and ends on 0xad")


def case_hex_is_lowercase_and_matches_bytes() raises:
    var hex = sha256_hex(_bytes_of("abc"))
    check(hex.byte_length() == 64, "64 hex chars, got " + String(hex.byte_length()))
    var lower = True
    for i in range(hex.byte_length()):
        var c = Int(hex.unsafe_ptr()[unsafe_offset=i])
        if not ((c >= 48 and c <= 57) or (c >= 97 and c <= 102)):
            lower = False
    check(lower, "the alphabet is 0-9a-f")
    # Re-render the byte digest: the hex must be exactly that.
    var d = sha256(_bytes_of("abc"))
    var rebuilt = String()
    var table = String("0123456789abcdef")
    for i in range(32):
        rebuilt += String(table[byte=Int(d[i] >> 4)])
        rebuilt += String(table[byte=Int(d[i] & 0x0f)])
    check(rebuilt == hex, "hex renders the byte digest, not something else")


def case_rotr_rotates_right() raises:
    """``_rotr`` is the primitive every round depends on."""
    check(_rotr(UInt32(0b0001), 1) == UInt32(0b10000000000000000000000000000000), "1 rotated right one bit wraps to the top")
    check(_rotr(UInt32(0x80000000), 1) == UInt32(0x40000000), "the top bit walks down")
    check(_rotr(UInt32(0x12345678), 0) == UInt32(0x12345678), "zero rotation is identity")
    check(_rotr(UInt32(0x12345678), 32) == UInt32(0x12345678), "a full turn is identity")


def main() raises:
    case_published_vectors()
    case_padding_boundaries_match_hashlib()
    case_digest_is_thirty_two_bytes()
    case_hex_is_lowercase_and_matches_bytes()
    case_rotr_rotates_right()
    print("all sha256 cases passed")
