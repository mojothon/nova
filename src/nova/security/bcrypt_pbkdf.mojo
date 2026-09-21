"""
``bcrypt_pbkdf`` — the KDF behind Nova's password hashes, in pure Mojo.

A port of OpenBSD's ``bcrypt_pbkdf.c`` (Ted Unangst, 2013): SHA-512
feeds a salt into an EksBlowfish state, the magic string is encrypted
through it 64 times, and the outer loop repeats that *rounds* times,
XORing the blocks together.  The result is spread over the output with
a stride so that no prefix of the key can be produced without finishing
every round — the property plain PBKDF1-style truncation would lose.

Used by :mod:`nova.security.hash`, which until now reached the same
computation through the ``mojo_bcrypt`` Python shim.
"""

from std.collections import List

from nova.security.blowfish import Blowfish
from nova.security.sha512 import sha512

comptime BCRYPT_BLOCKS = 8
"""Words in the magic string (32 bytes / 4)."""

comptime BCRYPT_HASHSIZE = 32
"""Bytes produced by one :func:`_bcrypt_hash` call."""

comptime MAX_KEY_BYTES = BCRYPT_HASHSIZE * BCRYPT_HASHSIZE
"""Hard cap on derived bytes (1 KiB), inherited from the C original."""

comptime MAX_SALT_BYTES = 1 << 20
"""Hard cap on salt length (1 MiB), inherited from the C original."""


def _magic_bytes() -> List[UInt8]:
    """``"OxychromaticBlowfishSwatDynamite"`` as bytes.

    The string bcrypt encrypts to produce its output.  It is a
    fixed 32-byte constant, spelled out here so nothing about the
    algorithm depends on a runtime string encoding.
    """
    var text = "OxychromaticBlowfishSwatDynamite"
    var out = List[UInt8]()
    var p = text.unsafe_ptr()
    for i in range(text.byte_length()):
        out.append(p.unsafe_offset(i)[])
    return out^


def _bcrypt_hash(sha2pass: List[UInt8], sha2salt: List[UInt8]) raises -> List[UInt8]:
    """One bcrypt block: EksBlowfish salted by *sha2salt*, keyed by *sha2pass*.

    Args:
        sha2pass: SHA-512 of the password (64 bytes).
        sha2salt: SHA-512 of the salt/counter (64 bytes).

    Returns:
        The 32-byte bcrypt hash block.
    """
    var state = Blowfish()
    state.expandstate(sha2salt, sha2pass)
    for _ in range(64):
        state.expand0state(sha2salt)
        state.expand0state(sha2pass)

    var magic = _magic_bytes()
    var cdata = List[UInt32]()
    for _ in range(BCRYPT_BLOCKS):
        cdata.append(state._stream2word(magic))
    for _ in range(64):
        for b in range(BCRYPT_BLOCKS // 2):
            state._encipher(cdata, b * 2)

    # Byte order matters and is easy to get backwards.  The C original
    # stores the low byte first (``out[4 * i + 0] = cdata[i] & 0xff``),
    # so the words are serialized little-endian even though Blowfish
    # itself always reads its input words big-endian.
    var out = List[UInt8]()
    for i in range(BCRYPT_BLOCKS):
        var w = cdata[i]
        out.append(UInt8(Int(w & 0xFF)))
        out.append(UInt8(Int((w >> 8) & 0xFF)))
        out.append(UInt8(Int((w >> 16) & 0xFF)))
        out.append(UInt8(Int((w >> 24) & 0xFF)))
    return out^


def bcrypt_pbkdf(
    password: List[UInt8],
    salt: List[UInt8],
    key_bytes: Int,
    rounds: Int,
) raises -> List[UInt8]:
    """Derive *key_bytes* from *password* and *salt* with bcrypt_pbkdf.

    Args:
        password: Password bytes (must be non-empty).
        salt: Salt bytes (must be non-empty and ≤ 1 MiB).
        key_bytes: Desired key length in bytes (1 … 1024).
        rounds: Linear iteration count (≥ 1).  Nova hashes with 50.

    Returns:
        The derived key.

    Raises:
        Error: If any argument is outside the range the algorithm
            accepts.  These mirror the C implementation's checks —
            silently deriving from an empty password or with zero
            rounds would be a security bug, not a convenience.
    """
    if rounds < 1:
        raise Error("bcrypt_pbkdf: rounds must be >= 1")
    if len(password) == 0:
        raise Error("bcrypt_pbkdf: password must not be empty")
    if len(salt) == 0:
        raise Error("bcrypt_pbkdf: salt must not be empty")
    if key_bytes == 0 or key_bytes > MAX_KEY_BYTES:
        raise Error(
            "bcrypt_pbkdf: key_bytes must be 1.."
            + String(MAX_KEY_BYTES)
            + " (got "
            + String(key_bytes)
            + ")"
        )
    if len(salt) > MAX_SALT_BYTES:
        raise Error("bcrypt_pbkdf: salt must not exceed 1 MiB")

    # Spread each block's bytes over the whole key (see the module
    # docstring): block `count` contributes out[i] at i*stride+(count-1).
    var stride = (key_bytes + BCRYPT_HASHSIZE - 1) // BCRYPT_HASHSIZE
    var amt = (key_bytes + stride - 1) // stride

    var countsalt = salt.copy()
    countsalt.append(UInt8(0))
    countsalt.append(UInt8(0))
    countsalt.append(UInt8(0))
    countsalt.append(UInt8(0))
    var salt_len = len(salt)

    var sha2pass = sha512(password)

    var key = List[UInt8]()
    for _ in range(key_bytes):
        key.append(UInt8(0))

    var remaining = key_bytes
    var count = 1
    while remaining > 0:
        # Big-endian counter appended to the salt, as in the original.
        countsalt[salt_len] = UInt8((count >> 24) & 0xFF)
        countsalt[salt_len + 1] = UInt8((count >> 16) & 0xFF)
        countsalt[salt_len + 2] = UInt8((count >> 8) & 0xFF)
        countsalt[salt_len + 3] = UInt8(count & 0xFF)

        var sha2salt = sha512(countsalt)
        var tmpout = _bcrypt_hash(sha2pass, sha2salt)
        var out = tmpout.copy()
        for _ in range(1, rounds):
            sha2salt = sha512(tmpout)
            tmpout = _bcrypt_hash(sha2pass, sha2salt)
            for j in range(BCRYPT_HASHSIZE):
                out[j] = out[j] ^ tmpout[j]

        var take = amt
        if take > remaining:
            take = remaining
        var i = 0
        while i < take:
            var dest = i * stride + (count - 1)
            if dest >= key_bytes:
                break
            key[dest] = out[i]
            i += 1
        remaining -= i
        count += 1

    return key^
