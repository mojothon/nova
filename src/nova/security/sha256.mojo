"""Pure-Mojo SHA-256 (FIPS 180-4) — no libcrypto link, no Python ``hashlib``.

The MCP OAuth module only needs SHA-256 for PKCE S256 challenges.
Binding libcrypto for that would add a link-time dependency to every
nova build (the conda env ships only ``libcrypto.so.3`` with no
unversioned symlink), and ``hashlib`` costs a CPython round-trip.  The
implementation below is the textbook FIPS 180-4 §6.2.2 compression
function on ``UInt32`` lanes; correctness is pinned against the
NIST/RFC 6234 test vectors (see ``tests/test_pkce.mojo``).
"""

from std.collections import List


def _k_constants() -> List[UInt32]:
    """The 64 SHA-256 round constants (FIPS 180-4 §4.2.2)."""
    var k = List[UInt32]()
    k.append(UInt32(0x428a2f98))
    k.append(UInt32(0x71374491))
    k.append(UInt32(0xb5c0fbcf))
    k.append(UInt32(0xe9b5dba5))
    k.append(UInt32(0x3956c25b))
    k.append(UInt32(0x59f111f1))
    k.append(UInt32(0x923f82a4))
    k.append(UInt32(0xab1c5ed5))
    k.append(UInt32(0xd807aa98))
    k.append(UInt32(0x12835b01))
    k.append(UInt32(0x243185be))
    k.append(UInt32(0x550c7dc3))
    k.append(UInt32(0x72be5d74))
    k.append(UInt32(0x80deb1fe))
    k.append(UInt32(0x9bdc06a7))
    k.append(UInt32(0xc19bf174))
    k.append(UInt32(0xe49b69c1))
    k.append(UInt32(0xefbe4786))
    k.append(UInt32(0x0fc19dc6))
    k.append(UInt32(0x240ca1cc))
    k.append(UInt32(0x2de92c6f))
    k.append(UInt32(0x4a7484aa))
    k.append(UInt32(0x5cb0a9dc))
    k.append(UInt32(0x76f988da))
    k.append(UInt32(0x983e5152))
    k.append(UInt32(0xa831c66d))
    k.append(UInt32(0xb00327c8))
    k.append(UInt32(0xbf597fc7))
    k.append(UInt32(0xc6e00bf3))
    k.append(UInt32(0xd5a79147))
    k.append(UInt32(0x06ca6351))
    k.append(UInt32(0x14292967))
    k.append(UInt32(0x27b70a85))
    k.append(UInt32(0x2e1b2138))
    k.append(UInt32(0x4d2c6dfc))
    k.append(UInt32(0x53380d13))
    k.append(UInt32(0x650a7354))
    k.append(UInt32(0x766a0abb))
    k.append(UInt32(0x81c2c92e))
    k.append(UInt32(0x92722c85))
    k.append(UInt32(0xa2bfe8a1))
    k.append(UInt32(0xa81a664b))
    k.append(UInt32(0xc24b8b70))
    k.append(UInt32(0xc76c51a3))
    k.append(UInt32(0xd192e819))
    k.append(UInt32(0xd6990624))
    k.append(UInt32(0xf40e3585))
    k.append(UInt32(0x106aa070))
    k.append(UInt32(0x19a4c116))
    k.append(UInt32(0x1e376c08))
    k.append(UInt32(0x2748774c))
    k.append(UInt32(0x34b0bcb5))
    k.append(UInt32(0x391c0cb3))
    k.append(UInt32(0x4ed8aa4a))
    k.append(UInt32(0x5b9cca4f))
    k.append(UInt32(0x682e6ff3))
    k.append(UInt32(0x748f82ee))
    k.append(UInt32(0x78a5636f))
    k.append(UInt32(0x84c87814))
    k.append(UInt32(0x8cc70208))
    k.append(UInt32(0x90befffa))
    k.append(UInt32(0xa4506ceb))
    k.append(UInt32(0xbef9a3f7))
    k.append(UInt32(0xc67178f2))
    return k^


def _rotr(x: UInt32, n: Int) -> UInt32:
    """Rotate *x* right by *n* bits."""
    return (x >> UInt32(n)) | (x << UInt32(32 - n))


def _sha256_compress(mut h: List[UInt32], block: List[UInt8]):
    """One 64-byte block through the FIPS 180-4 compression function."""
    # 构建大端 UInt32 消息字
    var m = List[UInt32]()
    for i in range(16):
        var v: UInt32 = 0
        for j in range(4):
            v = (v << 8) | UInt32(block[i * 4 + j])
        m.append(v)
    for i in range(16, 64):
        var s0 = (
            _rotr(m[i - 15], 7) ^ _rotr(m[i - 15], 18) ^ (m[i - 15] >> UInt32(3))
        )
        var s1 = (
            _rotr(m[i - 2], 17) ^ _rotr(m[i - 2], 19) ^ (m[i - 2] >> UInt32(10))
        )
        m.append(m[i - 16] + s0 + m[i - 7] + s1)
    var k = _k_constants()
    var a = h[0]
    var b = h[1]
    var c = h[2]
    var d = h[3]
    var e = h[4]
    var f = h[5]
    var g = h[6]
    var hh = h[7]
    for i in range(64):
        var s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25)
        var ch = (e & f) ^ ((~e) & g)
        var temp1 = hh + s1 + ch + k[i] + m[i]
        var s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22)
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


def sha256(data: List[UInt8]) raises -> List[UInt8]:
    """SHA-256 digest of *data* as 32 bytes.

    Raises:
        Error: Never in practice (message < 2^61 bytes is unenforceable
        but inputs here are verifier strings).
    """
    var h = List[UInt32]()
    h.append(UInt32(0x6a09e667))
    h.append(UInt32(0xbb67ae85))
    h.append(UInt32(0x3c6ef372))
    h.append(UInt32(0xa54ff53a))
    h.append(UInt32(0x510e527f))
    h.append(UInt32(0x9b05688c))
    h.append(UInt32(0x1f83d9ab))
    h.append(UInt32(0x5be0cd19))
    # 填充:0x80 + 零 + 8 字节大端位长
    var bit_len = UInt64(len(data)) * 8
    var padded = data.copy()
    padded.append(0x80)
    while len(padded) % 64 != 56:
        padded.append(0)
    for i in range(8):
        padded.append(UInt8(Int((bit_len >> UInt64(8 * (7 - i))) & 0xFF)))
    for i in range(0, len(padded), 64):
        var block = List[UInt8]()
        for j in range(64):
            block.append(padded[i + j])
        _sha256_compress(h, block)
    var out = List[UInt8]()
    for i in range(8):
        for j in range(4):
            out.append(
                UInt8(Int((h[i] >> UInt32(8 * (3 - j))) & 0xFF))
            )
    return out^


def sha256_hex(data: List[UInt8]) raises -> String:
    """SHA-256 digest of *data* as 64 lowercase hex chars."""
    var out = String()
    for b in sha256(data):
        var hi = Int(b >> 4)
        var lo = Int(b & 0x0f)
        var hex = String("0123456789abcdef")
        out += String(hex[byte=hi])
        out += String(hex[byte=lo])
    return out
