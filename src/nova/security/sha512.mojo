"""
SHA-512 (FIPS 180-4) — pure Mojo, no Python ``hashlib``.

Nova already had SHA-256 (:mod:`nova.security.sha256`); SHA-512 is the
same construction at 64-bit width: 80 rounds, 128-byte blocks, a
128-bit big-endian length in the padding, and eight 64-bit words of
output.  It exists because bcrypt_pbkdf hashes with SHA-512, and a
password KDF must not be the one place that still needs Python.

The 80 round constants are the fractional parts of the cube roots of
the first 80 primes; the eight initial values those of the square
roots of the first eight primes.  Both were generated from those
definitions and checked against ``hashlib`` before being frozen here.
"""

from std.collections import List


def _k_constants() -> List[UInt64]:
    """The 80 SHA-512 round constants (cube roots of the first 80 primes)."""
    var k = List[UInt64]()
    k.append(UInt64(0x428a2f98d728ae22))
    k.append(UInt64(0x7137449123ef65cd))
    k.append(UInt64(0xb5c0fbcfec4d3b2f))
    k.append(UInt64(0xe9b5dba58189dbbc))
    k.append(UInt64(0x3956c25bf348b538))
    k.append(UInt64(0x59f111f1b605d019))
    k.append(UInt64(0x923f82a4af194f9b))
    k.append(UInt64(0xab1c5ed5da6d8118))
    k.append(UInt64(0xd807aa98a3030242))
    k.append(UInt64(0x12835b0145706fbe))
    k.append(UInt64(0x243185be4ee4b28c))
    k.append(UInt64(0x550c7dc3d5ffb4e2))
    k.append(UInt64(0x72be5d74f27b896f))
    k.append(UInt64(0x80deb1fe3b1696b1))
    k.append(UInt64(0x9bdc06a725c71235))
    k.append(UInt64(0xc19bf174cf692694))
    k.append(UInt64(0xe49b69c19ef14ad2))
    k.append(UInt64(0xefbe4786384f25e3))
    k.append(UInt64(0x0fc19dc68b8cd5b5))
    k.append(UInt64(0x240ca1cc77ac9c65))
    k.append(UInt64(0x2de92c6f592b0275))
    k.append(UInt64(0x4a7484aa6ea6e483))
    k.append(UInt64(0x5cb0a9dcbd41fbd4))
    k.append(UInt64(0x76f988da831153b5))
    k.append(UInt64(0x983e5152ee66dfab))
    k.append(UInt64(0xa831c66d2db43210))
    k.append(UInt64(0xb00327c898fb213f))
    k.append(UInt64(0xbf597fc7beef0ee4))
    k.append(UInt64(0xc6e00bf33da88fc2))
    k.append(UInt64(0xd5a79147930aa725))
    k.append(UInt64(0x06ca6351e003826f))
    k.append(UInt64(0x142929670a0e6e70))
    k.append(UInt64(0x27b70a8546d22ffc))
    k.append(UInt64(0x2e1b21385c26c926))
    k.append(UInt64(0x4d2c6dfc5ac42aed))
    k.append(UInt64(0x53380d139d95b3df))
    k.append(UInt64(0x650a73548baf63de))
    k.append(UInt64(0x766a0abb3c77b2a8))
    k.append(UInt64(0x81c2c92e47edaee6))
    k.append(UInt64(0x92722c851482353b))
    k.append(UInt64(0xa2bfe8a14cf10364))
    k.append(UInt64(0xa81a664bbc423001))
    k.append(UInt64(0xc24b8b70d0f89791))
    k.append(UInt64(0xc76c51a30654be30))
    k.append(UInt64(0xd192e819d6ef5218))
    k.append(UInt64(0xd69906245565a910))
    k.append(UInt64(0xf40e35855771202a))
    k.append(UInt64(0x106aa07032bbd1b8))
    k.append(UInt64(0x19a4c116b8d2d0c8))
    k.append(UInt64(0x1e376c085141ab53))
    k.append(UInt64(0x2748774cdf8eeb99))
    k.append(UInt64(0x34b0bcb5e19b48a8))
    k.append(UInt64(0x391c0cb3c5c95a63))
    k.append(UInt64(0x4ed8aa4ae3418acb))
    k.append(UInt64(0x5b9cca4f7763e373))
    k.append(UInt64(0x682e6ff3d6b2b8a3))
    k.append(UInt64(0x748f82ee5defb2fc))
    k.append(UInt64(0x78a5636f43172f60))
    k.append(UInt64(0x84c87814a1f0ab72))
    k.append(UInt64(0x8cc702081a6439ec))
    k.append(UInt64(0x90befffa23631e28))
    k.append(UInt64(0xa4506cebde82bde9))
    k.append(UInt64(0xbef9a3f7b2c67915))
    k.append(UInt64(0xc67178f2e372532b))
    k.append(UInt64(0xca273eceea26619c))
    k.append(UInt64(0xd186b8c721c0c207))
    k.append(UInt64(0xeada7dd6cde0eb1e))
    k.append(UInt64(0xf57d4f7fee6ed178))
    k.append(UInt64(0x06f067aa72176fba))
    k.append(UInt64(0x0a637dc5a2c898a6))
    k.append(UInt64(0x113f9804bef90dae))
    k.append(UInt64(0x1b710b35131c471b))
    k.append(UInt64(0x28db77f523047d84))
    k.append(UInt64(0x32caab7b40c72493))
    k.append(UInt64(0x3c9ebe0a15c9bebc))
    k.append(UInt64(0x431d67c49c100d4c))
    k.append(UInt64(0x4cc5d4becb3e42b6))
    k.append(UInt64(0x597f299cfc657e2a))
    k.append(UInt64(0x5fcb6fab3ad6faec))
    k.append(UInt64(0x6c44198c4a475817))
    return k^


def _h_init() -> List[UInt64]:
    """The eight initial hash values (square roots of the first 8 primes)."""
    var h = List[UInt64]()
    h.append(UInt64(0x6a09e667f3bcc908))
    h.append(UInt64(0xbb67ae8584caa73b))
    h.append(UInt64(0x3c6ef372fe94f82b))
    h.append(UInt64(0xa54ff53a5f1d36f1))
    h.append(UInt64(0x510e527fade682d1))
    h.append(UInt64(0x9b05688c2b3e6c1f))
    h.append(UInt64(0x1f83d9abfb41bd6b))
    h.append(UInt64(0x5be0cd19137e2179))
    return h^


def _rotr(x: UInt64, n: Int) -> UInt64:
    """Rotate *x* right by *n* bits."""
    return (x >> UInt64(n)) | (x << UInt64(64 - n))


def _sha512_compress(mut h: List[UInt64], block: List[UInt8]):
    """One 128-byte block through the FIPS 180-4 compression function."""
    # 大端 UInt64 消息字
    var m = List[UInt64]()
    for i in range(16):
        var v: UInt64 = 0
        for j in range(8):
            v = (v << 8) | UInt64(block[i * 8 + j])
        m.append(v)
    # Every operand is copied into a local before the append: taking
    # interior references into ``m`` and then growing the list in the
    # same expression leaves them dangling, which silently reads the
    # wrong word — and does so only for blocks whose neighbour is
    # non-zero, so an all-zero block hides it.
    for i in range(16, 80):
        var w15 = m[i - 15]
        var w2 = m[i - 2]
        var w16 = m[i - 16]
        var w7 = m[i - 7]
        var s0 = _rotr(w15, 1) ^ _rotr(w15, 8) ^ (w15 >> UInt64(7))
        var s1 = _rotr(w2, 19) ^ _rotr(w2, 61) ^ (w2 >> UInt64(6))
        m.append(w16 + s0 + w7 + s1)
    var k = _k_constants()
    var a = h[0]
    var b = h[1]
    var c = h[2]
    var d = h[3]
    var e = h[4]
    var f = h[5]
    var g = h[6]
    var hh = h[7]
    for i in range(80):
        var s1 = _rotr(e, 14) ^ _rotr(e, 18) ^ _rotr(e, 41)
        var ch = (e & f) ^ ((~e) & g)
        var temp1 = hh + s1 + ch + k[i] + m[i]
        var s0 = _rotr(a, 28) ^ _rotr(a, 34) ^ _rotr(a, 39)
        var maj = (a & b) ^ (a & c) ^ (b & c)
        var temp2 = s0 + maj
        hh = g
        g = f
        f = e
        e = d + temp1
        d = c
        c = b
        b = a
        a = temp1 + temp2
    h[0] += a
    h[1] += b
    h[2] += c
    h[3] += d
    h[4] += e
    h[5] += f
    h[6] += g
    h[7] += hh


def sha512(data: List[UInt8]) raises -> List[UInt8]:
    """SHA-512 digest of *data* as 64 bytes.

    Args:
        data: Message bytes.

    Returns:
        The 64-byte digest.
    """
    var h = _h_init()
    # 填充:0x80 + 零 + 16 字节大端位长(SHA-512 用 128 位长度字段)
    var bit_len = UInt64(len(data)) * 8
    var padded = data.copy()
    padded.append(0x80)
    while len(padded) % 128 != 112:
        padded.append(0)
    # The length field is 16 bytes, but a shift of 64 or more is not
    # "zero" in Mojo — it wraps — so the eight high bytes are written
    # literally instead of being derived by shifting past the width.
    for _ in range(8):
        padded.append(UInt8(0))
    for i in range(8):
        padded.append(UInt8(Int((bit_len >> UInt64(8 * (7 - i))) & 0xFF)))
    for i in range(0, len(padded), 128):
        var block = List[UInt8]()
        for j in range(128):
            block.append(padded[i + j])
        _sha512_compress(h, block)
    var out = List[UInt8]()
    for i in range(8):
        for j in range(8):
            out.append(UInt8(Int((h[i] >> UInt64(8 * (7 - j))) & 0xFF)))
    return out^


def sha512_hex(data: List[UInt8]) raises -> String:
    """SHA-512 digest of *data* as 128 lowercase hex chars."""
    var out = String()
    for b in sha512(data):
        var hi = Int(b >> 4)
        var lo = Int(b & 0x0F)
        var hex = String("0123456789abcdef")
        out += String(hex[byte=hi])
        out += String(hex[byte=lo])
    return out
