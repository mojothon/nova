"""
Password hashing powered by the mojo-bcrypt native KDF.

Delegates the heavy bcrypt_pbkdf computation to ``mojo_bcrypt.kdf()``
which runs the SHA-512 + EksBlowfish loop entirely in compiled Mojo
(no Python ``bcrypt`` package needed for new hashes).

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

    var hashed = hash_password("s3cret!!")
    assert verify_password("s3cret!!", hashed)
    assert not verify_password("wrong", hashed)
"""

from std.python import Python, PythonObject

from nova.core.optional_deps import require_python_module
from nova.core.rand import constant_time_compare, random_bytes, random_hex

# ── Default KDF rounds (linear, NOT log2) ────────────────────────────
# 50 rounds means every bcrypt_pbkdf block runs through the full
# SHA-512 -> bcrypt_hash chain 50× with independent salt counters,
# effectively equivalent to 2^12 bcrypt cost at the inner level.
# Safe for production; increase to 100+ for higher security at the
# cost of login latency.
comptime DEFAULT_ROUNDS = 50
comptime KEY_BYTES = 32       # 256‑bit derived key
comptime SALT_BYTES = 16      # 128‑bit random salt


# ── Module caches ────────────────────────────────────────────────────

def _mbc() raises -> PythonObject:
    """Return the cached ``mojo_bcrypt`` Python module.

    The module lives in the standalone ``mojo-bcrypt`` repository
    (dev-linked as ``../mojo-bcrypt``) and must be on ``sys.path``
    (set via ``PYTHONPATH`` in pixi activation or at runtime by
    ``main.mojo``).
    """
    var s = Python.import_module("sys")
    if Python.evaluate("lambda s: hasattr(s, '_nova_mbc')")(s):
        return s._nova_mbc
    var mbc = Python.import_module("mojo_bcrypt")
    s._nova_mbc = mbc
    return mbc


def _legacy_bcrypt() raises -> PythonObject:
    """Return the cached ``bcrypt`` Python module (legacy fallback).

    Only reached for ``$2b$`` hashes written before the native format — new
    hashes never touch ``bcrypt`` (see :func:`_mbc`). Missing ``bcrypt``
    therefore fails on *verify*, with an install hint, instead of being a
    startup-time requirement nobody asked for.
    """
    var s = Python.import_module("sys")
    if Python.evaluate("lambda s: hasattr(s, '_nova_bcrypt')")(s):
        return s._nova_bcrypt
    var bcrypt = require_python_module(
        "bcrypt",
        "verifying legacy $2b$ password hashes",
        "pixi add bcrypt (or: pip install bcrypt)",
    )
    s._nova_bcrypt = bcrypt
    return bcrypt


def _urandom(n: Int) raises -> PythonObject:
    """Return ``n`` OS-CSPRNG bytes as a Python ``bytes`` object.

    The bytes themselves are drawn natively from ``/dev/urandom``
    (:func:`nova.core.rand.random_bytes`); the Python ``bytes`` wrapper
    exists only because ``mojo_bcrypt.kdf`` is reached through Python
    interop and consumes ``bytes``.  No entropy passes through Python.
    """
    var hex_str = random_hex(n)
    return Python.evaluate("lambda h: bytes.fromhex(h)")(PythonObject(hex_str))


def _compare_digest(a: String, b: String) -> Bool:
    """Constant‑time byte comparison — native Mojo.

    Mirrors ``secrets.compare_digest`` with a fixed-timing loop over
    both byte payloads (no early exit); see
    :func:`nova.core.rand.constant_time_compare`.
    """
    return constant_time_compare(a, b)


# ── Public API ──────────────────────────────────────────────────────


def hash_password(plaintext: String) raises -> String:
    """Hash a plaintext password with mojo-bcrypt's native KDF.

    Steps:
    1. Generate 16 random salt bytes via the native OS CSPRNG
       (``/dev/urandom``).
    2. Derive a 32‑byte key via ``mojo_bcrypt.kdf(password, salt, 32, 50)``.
    3. Encode salt and key as hex; assemble the hash string.

    Falls back to Python ``bcrypt.hashpw`` when mojo-bcrypt is not on
    ``sys.path``, producing a legacy ``$2b$12$...`` hash.

    Args:
        plaintext: The user's password as a plain string.

    Returns:
        The nova‑bcrypt hash string (or legacy bcrypt on fallback).
    """
    try:
        var py_pw = PythonObject(plaintext).encode("utf-8")
        var salt = _urandom(SALT_BYTES)
        var key = _mbc().kdf(py_pw, salt, KEY_BYTES, DEFAULT_ROUNDS, True)

        var salt_hex = String(salt.hex())
        var hash_hex = String(key.hex())

        return (
            "$nova-bcrypt$"
            + String(DEFAULT_ROUNDS)
            + "$"
            + salt_hex
            + "$"
            + hash_hex
        )
    except:
        # mojo-bcrypt not available — fall back to Python bcrypt
        var bcrypt = _legacy_bcrypt()
        var py_bytes = PythonObject(plaintext).encode("utf-8")
        var hashed = bcrypt.hashpw(py_bytes, bcrypt.gensalt(rounds=12))
        return String(hashed.decode("utf-8"))


def verify_password(plaintext: String, hashed: String) raises -> Bool:
    """Verify a plaintext password against a stored hash.

    Auto‑detects the hash format:

    * ``$nova-bcrypt$...`` — verified via mojo-bcrypt's native KDF.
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

    Uses Python ``str.split`` to avoid Mojo ``List[StringSlice]`` type
    issues (``String.split`` returns a Mojo list, not ``PythonObject``).
    """
    var parts = Python.evaluate(
        "lambda s: s.split('$')"
    )(hashed)
    # parts: ["", "nova-bcrypt", "<rounds>", "<salt_hex>", "<hash_hex>"]

    var n = Int(py=Python.int(Python.evaluate("len")(parts)))
    if n < 5:
        return False

    var rounds_str = String(parts[2])
    var salt_hex = String(parts[3])
    var stored_hash_hex = String(parts[4])

    var py_pw = PythonObject(plaintext).encode("utf-8")

    # Re‑derive
    var salt = Python.evaluate(
        "lambda h: bytes.fromhex(h)"
    )(salt_hex)
    var rounds = _parse_int(rounds_str)
    if rounds <= 0:
        return False

    var key = _mbc().kdf(py_pw, salt, KEY_BYTES, rounds, True)
    var computed_hash_hex = String(key.hex())
    return _compare_digest(stored_hash_hex, computed_hash_hex)


def _verify_legacy_bcrypt(plaintext: String, hashed: String) raises -> Bool:
    """Fallback verification via Python ``bcrypt.checkpw``."""
    var bcrypt = _legacy_bcrypt()
    var py_pw = PythonObject(plaintext).encode("utf-8")
    var py_hash = PythonObject(hashed).encode("utf-8")
    var ok = bcrypt.checkpw(py_pw, py_hash)
    return Int(py=Python.int(ok)) == 1


def _parse_int(s: String) raises -> Int:
    """Parse a decimal integer string, returning 0 on failure."""
    try:
        return Int(py=Python.int(PythonObject(s)))
    except:
        return 0
