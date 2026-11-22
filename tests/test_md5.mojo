"""``security/md5`` — the from-scratch MD5, previously compile-only.

MD5 differs from the SHA family in three places that are easy to get
backwards, and each one is pinned here: words are read *little-endian*,
the length field is appended *little-endian*, and the step function
rotates *left*.  Expectations come from RFC 1321 vectors and from
Python's ``hashlib``.
"""

from std.collections import List
from std.python import Python

from nova.security.md5 import _rotl, md5, md5_hex
from nova.testing.check import check


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _hashlib_hex(data: String) raises -> String:
    var hfn = Python.evaluate(
        "lambda s: __import__('hashlib').md5(s.encode()).hexdigest()"
    )
    return String(py=hfn(data))


def case_rfc1321_vectors() raises:
    """The RFC 1321 test suite, byte for byte."""
    check(
        md5_hex(_bytes_of("")) == "d41d8cd98f00b204e9800998ecf8427e",
        "the empty-message digest",
    )
    check(
        md5_hex(_bytes_of("abc")) == "900150983cd24fb0d6963f7d28e17f72",
        "the abc vector",
    )
    check(
        md5_hex(_bytes_of("message digest"))
        == "f96b697d7cb7938d525a2f31aaf161d0",
        "the message-digest vector",
    )
    check(
        md5_hex(_bytes_of("12345678901234567890123456789012345678901234567890123456789012345678901234567890"))
        == "57edf4a22be3c955ac49da2e2107b67a",
        "the 80-digit vector (two blocks)",
    )


def case_padding_boundaries_match_hashlib() raises:
    """Lengths 0..130 against hashlib (55/56/57 and 63/64/65)."""
    for n in range(0, 131):
        var text = String()
        for _ in range(n):
            text += "a"
        var expected = _hashlib_hex(text)
        var got = md5_hex(_bytes_of(text))
        check(got == expected, "length " + String(n) + " must match hashlib")


def case_digest_is_sixteen_bytes_little_endian() raises:
    var d = md5(_bytes_of("abc"))
    check(len(d) == 16, "the digest is 16 bytes, got " + String(len(d)))
    check(Int(d[0]) == 0x90, "the digest starts little-endian: 0x90")
    check(Int(d[15]) == 0x72, "and ends on 0x72")


def case_hex_is_lowercase_and_matches_bytes() raises:
    var hex = md5_hex(_bytes_of("abc"))
    check(hex.byte_length() == 32, "32 hex chars, got " + String(hex.byte_length()))
    var lower = True
    for i in range(hex.byte_length()):
        var c = Int(hex.unsafe_ptr()[unsafe_offset=i])
        if not ((c >= 48 and c <= 57) or (c >= 97 and c <= 102)):
            lower = False
    check(lower, "the alphabet is 0-9a-f")
    var d = md5(_bytes_of("abc"))
    var rebuilt = String()
    var table = String("0123456789abcdef")
    for i in range(16):
        rebuilt += String(table[byte=Int(d[i] >> 4)])
        rebuilt += String(table[byte=Int(d[i] & 0x0F)])
    check(rebuilt == hex, "hex renders the byte digest, not something else")


def case_rotl_rotates_left() raises:
    """MD5 rotates left — the mirror image of SHA-256's ``_rotr``."""
    check(_rotl(UInt32(0x80000000), 1) == UInt32(1), "the top bit wraps to the bottom")
    check(_rotl(UInt32(1), 1) == UInt32(2), "1 shifts up one bit")
    check(_rotl(UInt32(0x12345678), 4) == UInt32(0x23456781), "the top nibble wraps around")
    check(_rotl(UInt32(0x12345678), 0) == UInt32(0x12345678), "zero rotation is identity")


def main() raises:
    case_rfc1321_vectors()
    case_padding_boundaries_match_hashlib()
    case_digest_is_sixteen_bytes_little_endian()
    case_hex_is_lowercase_and_matches_bytes()
    case_rotl_rotates_left()
    print("all md5 cases passed")
