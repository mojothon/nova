"""
Native bcrypt_pbkdf / SHA-512 — pinned against the reference implementations.

The point of this file is that a KDF cannot be reviewed by eye: every
number here is either a frozen golden produced by the ``mojo_bcrypt``
 KDF the framework used before, or a live comparison against
``hashlib`` / ``mojo_bcrypt`` in the same run.  The goldens are
written out literally so the suite still proves correctness on a
machine that has neither.

If a golden ever disagrees, the new implementation is wrong — the
vectors are output, not expectations we chose.
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.security.bcrypt_pbkdf import bcrypt_pbkdf
from nova.security.blowfish import Blowfish
from nova.security.blowfish_tables import s0_init, s1_init, s2_init, s3_init, p_init
from nova.security.hash import hash_password, verify_password
from nova.security.sha512 import sha512_hex
from nova.security.sha256 import sha256_hex
from nova.testing.check import check


# ── Helpers ──────────────────────────────────────────────────────────


def _bytes(s: String) -> List[UInt8]:
    """UTF‑8 bytes of *s* (test-local copy)."""
    var out = List[UInt8]()
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        out.append(p.unsafe_offset(i)[])
    return out^


def _hex(data: List[UInt8]) -> String:
    """Lowercase hex of *data* (test-local copy)."""
    var out = String()
    var table = String("0123456789abcdef")
    for b in data:
        out += String(table[byte=Int(b >> 4)])
        out += String(table[byte=Int(b & 0x0F)])
    return out


def _hex_word(w: UInt32) raises -> String:
    """8 lowercase hex digits of one 32-bit word (MSB first)."""
    var out = String()
    var table = String("0123456789abcdef")
    var shifts = List[Int](capacity=8)
    shifts.append(28)
    shifts.append(24)
    shifts.append(20)
    shifts.append(16)
    shifts.append(12)
    shifts.append(8)
    shifts.append(4)
    shifts.append(0)
    for shift in shifts:
        out += String(table[byte=Int((w >> UInt32(shift)) & UInt32(0x0F))])
    return out


def _unhex(s: String) -> List[UInt8]:
    """Decode hex bytes (test-local copy; goldens below are well formed)."""
    var out = List[UInt8]()
    var p = s.unsafe_ptr()
    var i = 0
    while i < s.byte_length():
        var c = Int(p.unsafe_offset(i)[])
        var d = Int(p.unsafe_offset(i + 1)[])
        var hi = c - 48 if c <= 57 else c - 87
        var lo = d - 48 if d <= 57 else d - 87
        out.append(UInt8(hi * 16 + lo))
        i += 2
    return out^


def _repeat(s: String, n: Int) -> String:
    """*s* concatenated *n* times."""
    var out = String()
    for _ in range(n):
        out += s
    return out


# ── SHA-512 ──────────────────────────────────────────────────────────


def test_sha512_matches_hashlib() raises:
    """Digest must equal ``hashlib.sha512`` across block boundaries.

    55/56/64/119/127/128/130 bytes sit on either side of the 112-byte
    padding boundary — the lengths where an off-by-one in the length
    field or the pad loop shows up.
    """
    var hashlib = Python.import_module("hashlib")
    var cases = List[String]()
    cases.append("")
    cases.append("abc")
    cases.append(_repeat("a", 55))
    cases.append(_repeat("a", 56))
    cases.append(_repeat("a", 64))
    cases.append(_repeat("a", 119))
    cases.append(_repeat("a", 127))
    cases.append(_repeat("a", 128))
    cases.append(_repeat("a", 130))
    cases.append("OxychromaticBlowfishSwatDynamite")
    cases.append("unicode-é中")

    for i in range(len(cases)):
        var got = sha512_hex(_bytes(cases[i]))
        var want = String(
            hashlib.sha512(PythonObject(cases[i]).encode("utf-8")).hexdigest()
        )
        check(
            got == want,
            "sha512 matches hashlib for input " + String(i) + " ("
            + String(cases[i].byte_length()) + " bytes)",
        )
    print("[PASS] sha512_matches_hashlib")


# ── bcrypt_pbkdf golden vectors ──────────────────────────────────────


def test_pbkdf_golden_vectors() raises:
    """Frozen outputs of the previously used KDF (password, salt, len, rounds).

    Produced with ``mojo_bcrypt.kdf`` — the shim this implementation
    replaces — and pasted here literally so the suite does not depend
    on that shim being installed.
    """
    var passwords = List[String]()
    var salts = List[String]()
    var lens = List[Int]()
    var rounds = List[Int]()
    var expected = List[String]()

    passwords.append("s3cret!!")
    salts.append("0123456789abcdef0123456789abcdef")
    lens.append(32)
    rounds.append(1)
    expected.append(
        "928609c1c2dc734c70c0c92f45c6e5b71dd1b5f9eea38cf7a4fe5e5c302033a2"
    )

    passwords.append("s3cret!!")
    salts.append("0123456789abcdef0123456789abcdef")
    lens.append(32)
    rounds.append(2)
    expected.append(
        "7887d8ad3c03e77d42e6f023a1428a89b87666ca2970a0ef53cdb1a60d2b4288"
    )

    passwords.append("s3cret!!")
    salts.append("0123456789abcdef0123456789abcdef")
    lens.append(32)
    rounds.append(5)
    expected.append(
        "272e2ec7a616610e0ecb83bf61099d08ef989c2343505153b2805714a87a04e4"
    )

    # 64 bytes: more than one 32-byte block, so the stride spread runs.
    passwords.append("correct horse battery staple")
    salts.append("00112233445566778899aabbccddeeff")
    lens.append(64)
    rounds.append(2)
    expected.append(
        "f5deef2419a21d8887fe79b79eeb8355ba89061d2143982edb0f564704f4f72e"
        "6edba51958a2fb4c284f7a1ea5643fa6dc6e9ebd09d70f04a96b505594796cbe"
    )

    # Single-byte salt: exercises the stream2word wrap.
    passwords.append("p")
    salts.append("00")
    lens.append(32)
    rounds.append(1)
    expected.append(
        "6d8cb038b96532fb5968d44340705e420ac82553b6aed7f32ba0f5bcac2a4607"
    )

    # Multi-byte UTF-8 password: bytes, not characters, feed the KDF.
    passwords.append("unicode-é中")
    salts.append("ffffffffffffffffffffffffffffffff")
    lens.append(32)
    rounds.append(3)
    expected.append(
        "b2045d2bb61495cfc5a6c213f0b9067d3c9e9cb2e8ceda4328123621dc570a5d"
    )

    for i in range(len(passwords)):
        var got = _hex(
            bcrypt_pbkdf(
                _bytes(passwords[i]), _unhex(salts[i]), lens[i], rounds[i]
            )
        )
        check(
            got == expected[i],
            "bcrypt_pbkdf golden " + String(i) + " (password '"
            + passwords[i] + "', " + String(lens[i]) + " bytes, "
            + String(rounds[i]) + " rounds)",
        )
    print("[PASS] pbkdf_golden_vectors")


def test_pbkdf_matches_live_reference() raises:
    """Compare against mojo_bcrypt in the same run, when it is importable.

    Skipped (not failed) when the standalone ``mojo-bcrypt`` repository
    is not on ``sys.path`` — the goldens above cover that case.
    """
    var mbc: PythonObject
    try:
        mbc = Python.import_module("mojo_bcrypt")
    except e:
        print("[SKIP] pbkdf_matches_live_reference (mojo_bcrypt not importable)")
        return

    var passwords = List[String]()
    var salts = List[String]()
    var lens = List[Int]()
    var rounds = List[Int]()
    passwords.append("s3cret!!")
    salts.append("0123456789abcdef0123456789abcdef")
    lens.append(32)
    rounds.append(3)
    passwords.append("another password")
    salts.append("8899aabbccddeeff0011223344556677")
    lens.append(64)
    rounds.append(2)
    passwords.append("unicode-é中")
    salts.append("0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f")
    lens.append(32)
    rounds.append(4)

    for i in range(len(passwords)):
        var got = _hex(
            bcrypt_pbkdf(
                _bytes(passwords[i]), _unhex(salts[i]), lens[i], rounds[i]
            )
        )
        var want = String(
            mbc.kdf(
                PythonObject(passwords[i]).encode("utf-8"),
                Python.evaluate("lambda h: bytes.fromhex(h)")(salts[i]),
                Python.int(lens[i]),
                Python.int(rounds[i]),
                True,
            ).hex()
        )
        check(
            got == want,
            "bcrypt_pbkdf matches mojo_bcrypt for case " + String(i),
        )
    print("[PASS] pbkdf_matches_live_reference")


# ── Argument validation ──────────────────────────────────────────────


def test_pbkdf_rejects_bad_arguments() raises:
    """Out-of-range inputs raise instead of quietly deriving something."""
    var pw = _bytes("pw")
    var salt = _unhex("0123456789abcdef")

    var zero_rounds_raised = False
    try:
        _ = bcrypt_pbkdf(pw, salt, 32, 0)
    except e:
        zero_rounds_raised = True
    check(zero_rounds_raised, "rounds=0 raises")

    var empty_password_raised = False
    try:
        _ = bcrypt_pbkdf(List[UInt8](), salt, 32, 1)
    except e:
        empty_password_raised = True
    check(empty_password_raised, "empty password raises")

    var empty_salt_raised = False
    try:
        _ = bcrypt_pbkdf(pw, List[UInt8](), 32, 1)
    except e:
        empty_salt_raised = True
    check(empty_salt_raised, "empty salt raises")

    var too_long_raised = False
    try:
        _ = bcrypt_pbkdf(pw, salt, 1025, 1)
    except e:
        too_long_raised = True
    check(too_long_raised, "key_bytes > 1024 raises")
    print("[PASS] pbkdf_rejects_bad_arguments")


# ── hash_password / verify_password ──────────────────────────────────


def test_hash_roundtrip() raises:
    """A hashed password verifies, and anything else does not."""
    var h = hash_password("s3cret!!")
    check(h.startswith("$nova-bcrypt$50$"), "hash uses the native format")
    check(verify_password("s3cret!!", h), "correct password verifies")
    check(not verify_password("wrong", h), "wrong password rejected")
    check(not verify_password("", h), "empty password rejected")
    print("[PASS] hash_roundtrip")


def test_verify_rejects_malformed() raises:
    """Malformed stored hashes are unverifiable, never truthy."""
    var h = hash_password("s3cret!!")
    # Keep the derived key but swap the salt: a valid-looking record that
    # simply cannot match, whichever way the last digit happened to fall.
    var key_part = String(h[byte=h.byte_length() - 64 :])
    check(
        not verify_password(
            "s3cret!!", "$nova-bcrypt$50$" + _repeat("1", 32) + "$" + key_part
        ),
        "different salt rejected",
    )
    check(
        not verify_password("s3cret!!", "$nova-bcrypt$50$" + _repeat("z", 32) + "$" + key_part),
        "non-hex salt rejected",
    )
    check(
        not verify_password("s3cret!!", "$nova-bcrypt$0$" + _repeat("0", 32) + "$" + key_part),
        "zero rounds rejected",
    )
    check(
        not verify_password("s3cret!!", "$nova-bcrypt$50$" + _repeat("0", 32)),
        "truncated hash rejected",
    )
    check(not verify_password("s3cret!!", "not-a-hash"), "garbage rejected")
    print("[PASS] verify_rejects_malformed")


# ── Runner ───────────────────────────────────────────────────────────


def test_multi_block_spread() raises:
    """Keys beyond one block interleave two chains — the spread is real.

    Every golden above is 32 or 64 bytes, so the block loop ran at most
    once and the spread arithmetic (``dest = i * stride + count - 1``,
    the big-endian counter byte) was never exercised past ``count = 1``.
    A 100-byte key forces ``count = 2`` with ``stride = 4``: block 1
    fills positions 4m, block 2 fills 4m+1, and the counter byte rides
    the salt as ``0x00000002``.  The two blocks are the *same chains*
    the 64-byte derivation runs (same salt, counter 1 then 2), so the
    interleaved output must line up with the 64-byte key byte-for-byte:

        k64[2m] == k100[4m]   and   k64[2m+1] == k100[4m+1]

    for m < 25 — a witness that does not depend on any frozen hash
    value.  The exact hex below additionally pins the whole layout
    (block 2's bytes land in the odd slots), computed once against this
    implementation and cross-checked by the relation above.
    """
    var pw = _bytes("s3cret!!")
    var salt = _unhex("0123456789abcdef0123456789abcdef")
    var k64 = _hex(bcrypt_pbkdf(pw, salt, 64, 2))
    var k100 = _hex(bcrypt_pbkdf(pw, salt, 100, 2))
    check(
        k64.byte_length() == 128 and k100.byte_length() == 200,
        "the keys come out at the asked sizes",
    )
    for m in range(25):
        check(
            String(k64[byte=4 * m : 4 * m + 2])
            == String(k100[byte=8 * m : 8 * m + 2]),
            "block 1 of the spread is the shared count=1 chain (m="
            + String(m)
            + ")",
        )
        check(
            String(k64[byte=4 * m + 2 : 4 * m + 4])
            == String(k100[byte=8 * m + 2 : 8 * m + 4]),
            "block 2 of the spread is the shared count=2 chain (m="
            + String(m)
            + ")",
        )
    check(
        k100
        == "7805125687a5183ad81a690ead4346c33c43b14603569a3be7b68a117d033798"
        + "4212fad8e644fadaf0fa437323cecd08a1c1cbe642e53fda8af9788f8914663d"
        + "b8f168fa762614d666acc213cac1f2d42925c6937006b800a00ce767ef7fce3c"
        + "530ccb12",
        "the interleave layout is pinned byte-for-byte",
    )


def test_blowfish_standard_vectors_and_short_key_stream() raises:
    """Schneier's ECB vectors through the EksBlowfish core, directly.

    The bcrypt goldens exercise the core only through the KDF, where a
    wrong Feistel half or a misaligned key stream shows up as "some
    other hash".  These are the published vectors for the plain cipher:
    the standard key schedule is exactly ``expand0state`` (key XORed
    into P, then a chained zero block re-encrypts every P and S word),
    so an 8-byte key of 0x00 with a zero plaintext must answer
    ``4EF99745 6198DD78`` — and the other two pinned pairs likewise.
    The short-key pin covers ``_stream2word``'s wrap: a 3-byte key
    cannot fill an 18-word P-array without the cursor restarting, and
    the P-array it produces (pinned, self-computed) moves the moment
    the wrap point drifts.
    """
    var zero_key = List[UInt8]()
    for _ in range(8):
        zero_key.append(UInt8(0))
    var bf1 = Blowfish()
    bf1.expand0state(zero_key)
    var d1 = List[UInt32]()
    d1.append(UInt32(0))
    d1.append(UInt32(0))
    bf1._encipher(d1, 0)
    check(
        _hex_word(d1[0]) == "4ef99745" and _hex_word(d1[1]) == "6198dd78",
        "the all-zero vector answers 4EF99745 6198DD78",
    )

    var ff_key = List[UInt8]()
    for _ in range(8):
        ff_key.append(UInt8(0xFF))
    var bf2 = Blowfish()
    bf2.expand0state(ff_key)
    var d2 = List[UInt32]()
    d2.append(UInt32(0xFFFFFFFF))
    d2.append(UInt32(0xFFFFFFFF))
    bf2._encipher(d2, 0)
    check(
        _hex_word(d2[0]) == "51866fd5" and _hex_word(d2[1]) == "b85ecb8a",
        "the all-FF vector answers 51866FD5 B85ECB8A",
    )

    var one_key = List[UInt8]()
    for _ in range(8):
        one_key.append(UInt8(0x11))
    var bf4 = Blowfish()
    bf4.expand0state(one_key)
    var d4 = List[UInt32]()
    d4.append(UInt32(0x11111111))
    d4.append(UInt32(0x11111111))
    bf4._encipher(d4, 0)
    check(
        _hex_word(d4[0]) == "2466dd87" and _hex_word(d4[1]) == "8b963c9d",
        "the 0x11 vector answers 2466DD87 8B963C9D",
    )

    var short = List[UInt8]()
    short.append(UInt8(ord("a")))
    short.append(UInt8(ord("b")))
    short.append(UInt8(ord("c")))
    var bfa = Blowfish()
    bfa.expand0state(short)
    var pin = String()
    for w in bfa.p:
        pin += _hex_word(w)
    check(
        pin
        == "caf158636429abba0cbc0f0482420ba014d5e3ba9056495e7ed5f83b665d6fd5"
        + "d8e30437a96fabcb1a4ae26d1c3d1109a0d01738b50a6cad5ae34f0a1353385c"
        + "05930f86973d9f7d",
        "a 3-byte key's P-array pins the stream cursor's wrap point",
    )


def test_blowfish_tables_match_pi() raises:
    """The 1042 init constants must be π's hex expansion, exactly.

    ``blowfish_tables.mojo`` is nothing but data and says so ("the
    hexadecimal expansion of π").  A single mistyped digit in any of the
    1042 words corrupts the key schedule, and the KATs only notice when
    the typo happens to land on a round they exercise.  Pinned whole:
    SHA-256 over the ASCII hex of every word in order (p, then s0..s3),
    against a digest computed from π by an independent Machin-formula
    computation — not from these tables.

    Counts and four spot values (first/last P word, first S0 word, last
    S3 word) make a block shift or truncation legible when the digest
    only says "wrong".
    """
    var p = p_init()
    var s0 = s0_init()
    var s1 = s1_init()
    var s2 = s2_init()
    var s3 = s3_init()
    check(len(p) == 18, "P-array must be 18 words")
    check(len(s0) == 256, "S-box 0 must be 256 words")
    check(len(s1) == 256, "S-box 1 must be 256 words")
    check(len(s2) == 256, "S-box 2 must be 256 words")
    check(len(s3) == 256, "S-box 3 must be 256 words")

    check(p[0] == UInt32(0x243F6A88), "P[0] is pi digits 1-8")
    check(p[17] == UInt32(0x8979FB1B), "P[17] is the last P word")
    check(s0[0] == UInt32(0xD1310BA6), "S0[0] starts the S-box block")
    check(s3[255] == UInt32(0x3AC372E6), "S3[255] ends the tables")

    var hex = String(capacity_bytes=1042 * 8)
    for i in range(len(p)):
        hex += _hex_word(p[i])
    for i in range(len(s0)):
        hex += _hex_word(s0[i])
    for i in range(len(s1)):
        hex += _hex_word(s1[i])
    for i in range(len(s2)):
        hex += _hex_word(s2[i])
    for i in range(len(s3)):
        hex += _hex_word(s3[i])
    check(hex.byte_length() == 1042 * 8, "all 1042 words serialized")
    check(
        sha256_hex(_bytes(hex))
        == "b46dc3f3fa23a8d5b68b48f28e8132000cf3820fe7ea531587cc012a08c56976",
        "the init tables must equal pi's hex expansion (digest mismatch)",
    )


def main() raises:
    test_blowfish_tables_match_pi()
    test_sha512_matches_hashlib()
    test_pbkdf_golden_vectors()
    test_pbkdf_matches_live_reference()
    test_pbkdf_rejects_bad_arguments()
    test_multi_block_spread()
    test_blowfish_standard_vectors_and_short_key_stream()
    test_hash_roundtrip()
    test_verify_rejects_malformed()

    print("")
    print("All bcrypt_pbkdf tests passed!")
