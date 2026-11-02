"""
Password hashing powered by Nova's own bcrypt_pbkdf.

The heavy KDF — SHA-512 plus the EksBlowfish loop — runs in pure Mojo
(:mod:`nova.security.bcrypt_pbkdf`), so new hashes need neither the
``mojo_bcrypt`` shim nor the Python ``bcrypt`` package.  Legacy
``$2b$`` hashes are still verified through Python ``bcrypt``: that
format carries its own KDF, and reimplementing it would risk
disagreeing with the hashes already stored in users' databases.

**Hash format**::

    $nova-bcrypt$<rounds>$<salt_hex>$<hash_hex>

* ``<rounds>`` — linear KDF rounds (default 50, ~bcrypt-equivalent).
* ``<salt_hex>`` — 16 random bytes as 32 hex chars.
* ``<hash_hex>`` — 32 derived bytes as 64 hex chars.

Legacy ``$2b$...`` hashes produced by the Python ``bcrypt`` library
are still verified correctly; new passwords are always written in
the native format.

Usage::

    from nova.security import hash_password, verify_password
    from nova.testing import check

    var hashed = hash_password("s3cret!!")
    check(verify_password("s3cret!!", hashed), "correct password verifies")
    check(not verify_password("wrong", hashed), "wrong password is rejected")

Not ``assert``: Mojo 1.0.0 compiles it to a no-op, so an assertion written
that way passes whatever the value is. See README「已知缺口」第 10 条.
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.core.optional_deps import require_python_module
from nova.core.rand import constant_time_compare, random_bytes
from nova.security.bcrypt_pbkdf import bcrypt_pbkdf

# ── Default KDF rounds (linear, NOT log2) ────────────────────────────
# 50 rounds means every bcrypt_pbkdf block runs through the full
# SHA-512 -> bcrypt_hash chain 50× with independent salt counters,
# effectively equivalent to 2^12 bcrypt cost at the inner level.
# Safe for production; increase to 100+ for higher security at the
# cost of login latency.
comptime DEFAULT_ROUNDS = 50
comptime KEY_BYTES = 32       # 256‑bit derived key
comptime SALT_BYTES = 16      # 128‑bit random salt


# ── Byte / hex helpers (native) ──────────────────────────────────────


def _bytes_of(s: String) -> List[UInt8]:
    """UTF‑8 bytes of *s*.

    Nova hashes the password as it was supplied; no normalisation is
    applied, because normalising here would silently change what
    existing hashes verify against.
    """
    var out = List[UInt8]()
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        out.append(p.unsafe_offset(i)[])
    return out^


def _to_hex(data: List[UInt8]) -> String:
    """Lowercase hex of *data* (two chars per byte)."""
    var out = String()
    var hex = String("0123456789abcdef")
    for b in data:
        out += String(hex[byte=Int(b >> 4)])
        out += String(hex[byte=Int(b & 0x0F)])
    return out


def _hex_nibble(c: UInt8) raises -> Int:
    """Value of one hex digit.

    Raises:
        Error: If *c* is not a hex digit.
    """
    if c >= 48 and c <= 57:
        return Int(c - 48)
    if c >= 97 and c <= 102:
        return Int(c - 87)
    if c >= 65 and c <= 70:
        return Int(c - 55)
    raise Error("nova.security.hash: not a hex digit")


def _from_hex(s: String) raises -> List[UInt8]:
    """Decode a hex string into bytes.

    Raises:
        Error: If *s* has odd length or contains a non‑hex digit.
    """
    var n = s.byte_length()
    if n % 2 != 0:
        raise Error("nova.security.hash: hex string has odd length")
    var out = List[UInt8]()
    var p = s.unsafe_ptr()
    var i = 0
    while i < n:
        var hi = _hex_nibble(p.unsafe_offset(i)[])
        var lo = _hex_nibble(p.unsafe_offset(i + 1)[])
        out.append(UInt8(hi * 16 + lo))
        i += 2
    return out^


def _split_dollar(s: String) -> List[String]:
    """Split *s* on ``$`` — the hash format's field separator.

    Returns every field including the empty ones, so
    ``$nova-bcrypt$50$<salt>$<hash>`` yields
    ``["", "nova-bcrypt", "50", "<salt>", "<hash>"]``.
    """
    var out = List[String]()
    var p = s.unsafe_ptr()
    var start = 0
    var i = 0
    while i <= s.byte_length():
        if i == s.byte_length() or p.unsafe_offset(i)[] == 36:
            out.append(String(s[byte=start:i]))
            start = i + 1
        i += 1
    return out^


def _parse_int(s: String) -> Int:
    """Parse a decimal integer string, returning 0 unless every byte is a digit."""
    var v = 0
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        var c = p.unsafe_offset(i)[]
        if c < 48 or c > 57:
            return 0
        v = v * 10 + Int(c - 48)
    return v


# ── Legacy bcrypt (Python) ───────────────────────────────────────────


def _legacy_bcrypt() raises -> PythonObject:
    """Return the cached ``bcrypt`` Python module (legacy fallback).

    Only reached for ``$2b$`` hashes written before the native format — new
    hashes never touch ``bcrypt``.  Missing ``bcrypt`` therefore fails on
    *verify*, with an install hint, instead of being a startup-time
    requirement nobody asked for.
    """
    var s = Python.import_module("sys")
    if Int(
        py=Python.int(
            Python.import_module("builtins").hasattr(
                s, PythonObject("_nova_bcrypt")
            )
        )
    ) == 1:
        return s._nova_bcrypt
    var bcrypt = require_python_module(
        "bcrypt",
        "verifying legacy $2b$ password hashes",
        "pixi add bcrypt (or: pip install bcrypt)",
    )
    s._nova_bcrypt = bcrypt
    return bcrypt


def _compare_digest(a: String, b: String) -> Bool:
    """Constant‑time byte comparison — native Mojo.

    Mirrors ``secrets.compare_digest`` with a fixed-timing loop over
    both byte payloads (no early exit); see
    :func:`nova.core.rand.constant_time_compare`.
    """
    return constant_time_compare(a, b)


# ── Public API ──────────────────────────────────────────────────────


def hash_password(plaintext: String) raises -> String:
    """Hash a plaintext password with Nova's native bcrypt_pbkdf.

    Steps:
    1. Generate 16 random salt bytes via the native OS CSPRNG
       (``/dev/urandom``).
    2. Derive a 32‑byte key with :func:`bcrypt_pbkdf` at
       ``DEFAULT_ROUNDS``.
    3. Encode salt and key as hex; assemble the hash string.

    Args:
        plaintext: The user's password as a plain string.

    Returns:
        The ``$nova-bcrypt$...`` hash string.

    Raises:
        Error: If the OS CSPRNG cannot be read.
    """
    var salt = random_bytes(SALT_BYTES)
    var key = bcrypt_pbkdf(_bytes_of(plaintext), salt, KEY_BYTES, DEFAULT_ROUNDS)
    return (
        "$nova-bcrypt$"
        + String(DEFAULT_ROUNDS)
        + "$"
        + _to_hex(salt)
        + "$"
        + _to_hex(key)
    )


def verify_password(plaintext: String, hashed: String) raises -> Bool:
    """Verify a plaintext password against a stored hash.

    Auto‑detects the hash format:

    * ``$nova-bcrypt$...`` — verified with the native KDF.
    * ``$2a$...`` / ``$2b$...`` / ``$2y$...`` — legacy fallback via
      Python ``bcrypt.checkpw``.
    * Anything else — returns ``False`` immediately.

    Args:
        plaintext: The password to check.
        hashed: The stored hash string.

    Returns:
        ``True`` if the password matches.
    """
    # ── Nova‑bcrypt format ─────────────────────────────────────
    if hashed.startswith("$nova-bcrypt$"):
        return _verify_nova_bcrypt(plaintext, hashed)

    # ── Legacy bcrypt format ($2a$ / $2b$ / $2y$) ──────────────
    if hashed.byte_length() >= 3:
        var p = hashed.unsafe_ptr()
        if p[unsafe_offset=0] == 36 and p[unsafe_offset=1] == 50:
            # "$2"
            return _verify_legacy_bcrypt(plaintext, hashed)

    return False


# ── Internal helpers ─────────────────────────────────────────────────


def _verify_nova_bcrypt(plaintext: String, hashed: String) raises -> Bool:
    """Parse ``$nova-bcrypt$<rounds>$<salt_hex>$<hash_hex>`` and re‑derive.

    A malformed field (odd hex, missing separator, nonsense round count)
    makes the stored hash unverifiable rather than raising — the caller
    asked "does this password match", not "is this record well formed".
    """
    # The KDF rejects an empty password outright; here that answer is
    # simply "no".  No stored hash can match it either, because
    # hash_password would have refused to produce one.
    if plaintext.byte_length() == 0:
        return False

    var parts = _split_dollar(hashed)
    if len(parts) < 5:
        return False
    var rounds_str = parts[2]
    var salt_hex = parts[3]
    var stored_hash_hex = parts[4]
    # Fixed field widths: a different length means a different format.
    if salt_hex.byte_length() != SALT_BYTES * 2:
        return False
    if stored_hash_hex.byte_length() != KEY_BYTES * 2:
        return False
    var rounds = _parse_int(rounds_str)
    if rounds <= 0:
        return False

    var salt: List[UInt8]
    try:
        salt = _from_hex(salt_hex)
    except e:
        return False

    var key = bcrypt_pbkdf(_bytes_of(plaintext), salt, KEY_BYTES, rounds)
    return _compare_digest(stored_hash_hex, _to_hex(key))


def _verify_legacy_bcrypt(plaintext: String, hashed: String) raises -> Bool:
    """Fallback verification via Python ``bcrypt.checkpw``."""
    var bcrypt = _legacy_bcrypt()
    var py_pw = PythonObject(plaintext).encode("utf-8")
    var py_hash = PythonObject(hashed).encode("utf-8")
    var ok = bcrypt.checkpw(py_pw, py_hash)
    return Int(py=Python.int(ok)) == 1
