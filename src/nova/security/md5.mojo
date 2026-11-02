"""Pure-Mojo MD5 (RFC 1321) — no Python ``hashlib`` round-trip.

MD5 is cryptographically broken and must never be used for passwords,
signatures, or anything adversarial.  It exists here for exactly one
reason: :data:`nova.middlewares.configs.CacheConfig.etag_algorithm`
offers ``"md5"`` as an ETag validator.  An ETag is a *cache validator*,
not a security primitive — it only has to change when the body changes.

Output is byte-for-byte identical to ``hashlib.md5(b).hexdigest()``
(verified against it, including the 55/56/63/64-byte padding boundaries).
"""

from std.collections import List


def _s_constants() -> List[Int]:
    """The 64 per-round left-rotation amounts (RFC 1321 §3.4 step 4)."""
    var s = List[Int]()
    for i in range(64):
        var r = i % 4
        var block = i // 16
        if block == 0:
            s.append(_pick(r, 7, 12, 17, 22))
        elif block == 1:
            s.append(_pick(r, 5, 9, 14, 20))
        elif block == 2:
            s.append(_pick(r, 4, 11, 16, 23))
        else:
            s.append(_pick(r, 6, 10, 15, 21))
    return s^


def _pick(i: Int, a: Int, b: Int, c: Int, d: Int) -> Int:
    """The *i*-th of four values (a tiny stand-in for list indexing)."""
    if i == 0:
        return a
    if i == 1:
        return b
    if i == 2:
        return c
    return d


def _k_constants() -> List[UInt32]:
    """T[i] = floor(2^32 * abs(sin(i + 1))) — RFC 1321 §3.4 constant table."""
    var k = List[UInt32]()
    k.append(UInt32(0xd76aa478))
    k.append(UInt32(0xe8c7b756))
    k.append(UInt32(0x242070db))
    k.append(UInt32(0xc1bdceee))
    k.append(UInt32(0xf57c0faf))
    k.append(UInt32(0x4787c62a))
    k.append(UInt32(0xa8304613))
    k.append(UInt32(0xfd469501))
    k.append(UInt32(0x698098d8))
    k.append(UInt32(0x8b44f7af))
    k.append(UInt32(0xffff5bb1))
    k.append(UInt32(0x895cd7be))
    k.append(UInt32(0x6b901122))
    k.append(UInt32(0xfd987193))
    k.append(UInt32(0xa679438e))
    k.append(UInt32(0x49b40821))
    k.append(UInt32(0xf61e2562))
    k.append(UInt32(0xc040b340))
    k.append(UInt32(0x265e5a51))
    k.append(UInt32(0xe9b6c7aa))
    k.append(UInt32(0xd62f105d))
    k.append(UInt32(0x02441453))
    k.append(UInt32(0xd8a1e681))
    k.append(UInt32(0xe7d3fbc8))
    k.append(UInt32(0x21e1cde6))
    k.append(UInt32(0xc33707d6))
    k.append(UInt32(0xf4d50d87))
    k.append(UInt32(0x455a14ed))
    k.append(UInt32(0xa9e3e905))
    k.append(UInt32(0xfcefa3f8))
    k.append(UInt32(0x676f02d9))
    k.append(UInt32(0x8d2a4c8a))
    k.append(UInt32(0xfffa3942))
    k.append(UInt32(0x8771f681))
    k.append(UInt32(0x6d9d6122))
    k.append(UInt32(0xfde5380c))
    k.append(UInt32(0xa4beea44))
    k.append(UInt32(0x4bdecfa9))
    k.append(UInt32(0xf6bb4b60))
    k.append(UInt32(0xbebfbc70))
    k.append(UInt32(0x289b7ec6))
    k.append(UInt32(0xeaa127fa))
    k.append(UInt32(0xd4ef3085))
    k.append(UInt32(0x04881d05))
    k.append(UInt32(0xd9d4d039))
    k.append(UInt32(0xe6db99e5))
    k.append(UInt32(0x1fa27cf8))
    k.append(UInt32(0xc4ac5665))
    k.append(UInt32(0xf4292244))
    k.append(UInt32(0x432aff97))
    k.append(UInt32(0xab9423a7))
    k.append(UInt32(0xfc93a039))
    k.append(UInt32(0x655b59c3))
    k.append(UInt32(0x8f0ccc92))
    k.append(UInt32(0xffeff47d))
    k.append(UInt32(0x85845dd1))
    k.append(UInt32(0x6fa87e4f))
    k.append(UInt32(0xfe2ce6e0))
    k.append(UInt32(0xa3014314))
    k.append(UInt32(0x4e0811a1))
    k.append(UInt32(0xf7537e82))
    k.append(UInt32(0xbd3af235))
    k.append(UInt32(0x2ad7d2bb))
    k.append(UInt32(0xeb86d391))
    return k^


def _rotl(x: UInt32, n: Int) -> UInt32:
    """Rotate *x* left by *n* bits (MD5 rotates left; SHA-256 rotates right)."""
    return (x << UInt32(n)) | (x >> UInt32(32 - n))


def _md5_compress(mut h: List[UInt32], block: List[UInt8]):
    """One 512-bit block: the 64-step MD5 compression function."""
    var m = List[UInt32]()
    for i in range(16):
        # Little-endian: MD5 words read LSB-first (SHA-256 reads MSB-first).
        var w = UInt32(0)
        for j in range(4):
            w |= UInt32(Int(block[i * 4 + j])) << UInt32(8 * j)
        m.append(w)

    var k = _k_constants()
    var s = _s_constants()
    var a = h[0]
    var b = h[1]
    var c = h[2]
    var d = h[3]

    for i in range(64):
        var f: UInt32
        var g: Int
        if i < 16:
            f = (b & c) | (~b & d)
            g = i
        elif i < 32:
            f = (d & b) | (~d & c)
            g = (5 * i + 1) % 16
        elif i < 48:
            f = b ^ c ^ d
            g = (3 * i + 5) % 16
        else:
            f = c ^ (b | ~d)
            g = (7 * i) % 16
        var tmp = d
        d = c
        c = b
        b = b + _rotl(a + f + k[i] + m[g], s[i])
        a = tmp

    h[0] = h[0] + a
    h[1] = h[1] + b
    h[2] = h[2] + c
    h[3] = h[3] + d


def md5(data: List[UInt8]) raises -> List[UInt8]:
    """MD5 digest of *data* as 16 bytes."""
    var h = List[UInt32]()
    h.append(UInt32(0x67452301))
    h.append(UInt32(0xefcdab89))
    h.append(UInt32(0x98badcfe))
    h.append(UInt32(0x10325476))

    # Padding: 0x80, zero-fill to 56 mod 64, then the 64-bit *little-endian*
    # bit length (SHA-256 appends it big-endian).
    var bit_len = UInt64(len(data)) * UInt64(8)
    var padded = data.copy()
    padded.append(UInt8(0x80))
    while len(padded) % 64 != 56:
        padded.append(UInt8(0))
    for i in range(8):
        padded.append(UInt8(Int((bit_len >> UInt64(8 * i)) & UInt64(0xFF))))

    for i in range(0, len(padded), 64):
        var block = List[UInt8]()
        for j in range(64):
            block.append(padded[i + j])
        _md5_compress(h, block)

    var out = List[UInt8]()
    for i in range(4):
        for j in range(4):
            out.append(UInt8(Int((h[i] >> UInt32(8 * j)) & UInt32(0xFF))))
    return out^


def md5_hex(data: List[UInt8]) raises -> String:
    """MD5 digest of *data* as 32 lowercase hex chars."""
    var out = String("")
    for b in md5(data):
        var hi = Int(b >> 4)
        var lo = Int(b & 0x0F)
        var hex = String("0123456789abcdef")
        out += String(hex[byte=hi])
        out += String(hex[byte=lo])
    return out
