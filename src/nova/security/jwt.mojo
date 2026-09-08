"""
JWT (JSON Web Token) — HS256 creation and verification in pure Mojo.

Uses flare's built-in HMAC-SHA256 and base64url primitives (OpenSSL
FFI) so no Python interop is needed for the crypto path.  The
serialisation format follows RFC 7519 (JWT) / RFC 7515 (JWS) with
the compact serialisation:

    base64url(header) . base64url(payload) . base64url(signature)

The signature algorithm is always HS256 (HMAC-SHA256).

Token claims (reserved):
* ``sub``   — user ID (string)
* ``role``  — user role (``admin`` / ``user`` / ``viewer``)
* ``email`` — user email (string), used by middleware to detect
  recycled user IDs after a database reset
* ``iat``   — issued-at Unix timestamp
* ``exp``   — expiration Unix timestamp

Usage::

    from nova.security import jwt_create, jwt_verify

    var token = jwt_create("my-secret", "42", "admin", "a@b.com", 86400)
    var payload = jwt_verify("my-secret", token)
    print(payload["sub"])   # "42"
    print(payload["role"])  # "admin"
    print(payload["email"]) # "a@b.com"
"""

from flare.crypto.hmac import hmac_sha256, base64url_encode, base64url_decode
from std.python import Python, PythonObject

from nova.core.clock import wall_clock_s


# ── Helpers ──────────────────────────────────────────────────────────


def _to_bytes(s: String) -> List[UInt8]:
    """Convert a Mojo ``String`` to ``List[UInt8]`` byte‑by‑byte.
    """
    var n = s.byte_length()
    var out = List[UInt8](capacity=n)
    var p = s.unsafe_ptr()
    for i in range(n):
        out.append(p[unsafe_offset=i])
    return out^


def _to_uint8_list(s: String) -> List[UInt8]:
    """Same as ``_to_bytes`` — alias for readability."""
    return _to_bytes(s)


def _now_unix() -> Int:
    """Return the current Unix epoch second — native.

    Reads ``CLOCK_REALTIME`` directly (no Python ``time`` round-trip);
    see :func:`nova.core.clock.wall_clock_s`.
    """
    return wall_clock_s()


def _json_escape(s: String) -> String:
    """Escape a string for embedding inside a JSON string literal.

    jwt_create assembles the payload JSON by hand, so any claim
    containing ``"``, ``\\`` or a control character must be escaped —
    otherwise the payload is malformed for every standard JWT consumer
    and a crafted value can smuggle extra claims (e.g. a second
    ``"role"``).  Byte-exact for UTF-8 input: only ASCII specials are
    rewritten, multi-byte sequences pass through untouched.
    """
    var out = String(capacity=s.byte_length() * 2)
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        var c = Int(p.unsafe_offset(i)[])
        if c == 34:  # '"'
            out += "\\\""
        elif c == 92:  # backslash
            out += "\\\\"
        elif c == 10:  # newline
            out += "\\n"
        elif c == 13:  # carriage return
            out += "\\r"
        elif c == 9:  # tab
            out += "\\t"
        elif c < 32:
            out += "\\u" + _hex4(c)
        else:
            out += chr(c)
    return out^


def _hex4(v: Int) -> String:
    """Format a byte as exactly 4 lowercase hex digits (no ``\\u``)."""
    var hex_chars = "0123456789abcdef"
    var out = String(capacity=4)
    for j in range(3, -1, -1):
        var nibble = hex_chars.unsafe_ptr().unsafe_offset((v >> (j * 4)) & 0xF)[]
        out += chr(Int(nibble))
    return out^


# ── JWT creation ────────────────────────────────────────────────────


def jwt_create(
    secret: String,
    user_id: String,
    role: String,
    email: String,
    expires_in: Int,
) raises -> String:
    """Create a signed HS256 JWT token.

    Args:
        secret: Shared secret key (>= 32 bytes recommended).
        user_id: Subject claim — typically the user's primary-key id.
        role: User role (``admin``, ``user``, ``viewer``).
        email: User email — used by middleware to detect recycled
            user IDs after a database reset.
        expires_in: Token lifetime in seconds (e.g. 86400 for 24 h).

    Returns:
        Compact JWT string: ``header.payload.signature``.

    The issued-at (``iat``) timestamp is set to ``time.time()``
    and expiration (``exp``) is ``iat + expires_in``.  The header
    is fixed ``{"alg":"HS256","typ":"JWT"}``.
    """
    var iat = _now_unix()
    var exp = iat + expires_in

    # Build JSON strings manually (no parser overhead).  String claims
    # are escaped so arbitrary user ids / emails / roles cannot corrupt
    # the payload JSON or smuggle extra claims (see _json_escape).
    var header_json = '{"alg":"HS256","typ":"JWT"}'
    var payload_json = (
        '{"sub":"' + _json_escape(user_id) + '"'
        + ',"role":"' + _json_escape(role) + '"'
        + ',"email":"' + _json_escape(email) + '"'
        + ',"iat":' + String(iat)
        + ',"exp":' + String(exp) + '}'
    )

    # Encode header + payload
    var header_b64 = base64url_encode(_to_bytes(header_json))
    var payload_b64 = base64url_encode(_to_bytes(payload_json))

    var signing_input = header_b64 + "." + payload_b64

    # HMAC-SHA256 sign
    var secret_bytes = _to_bytes(secret)
    var msg_bytes = _to_bytes(signing_input)
    var sig_bytes = hmac_sha256(secret_bytes, msg_bytes)
    var sig_b64 = base64url_encode(sig_bytes)

    return signing_input + "." + sig_b64


# ── JWT verification ────────────────────────────────────────────────


def jwt_verify(secret: String, token: String) raises -> PythonObject:
    """Verify a HS256 JWT and return the claims dictionary.

    Args:
        secret: Shared secret key.
        token: Compact JWT string.

    Returns:
        A Python ``dict`` with keys ``sub``, ``role``, ``iat``,
        ``exp`` (all strings — convert ``iat`` / ``exp`` with
        ``Python.int(d["iat"])`` if needed).

    Raises:
        Error: Token expired, signature invalid, or malformed.

    Verification steps:
    1. Split token into 3 parts.
    2. Recompute HMAC-SHA256 of ``header.payload``.
    3. Constant-time compare signature.
    4. Check ``exp`` claim against current time.
    """
    # ── Split token into 3 segments ──────────────────────────────
    var dot1 = _find(token, ".", 0)
    var dot2 = _find(token, ".", dot1 + 1)

    if dot1 == -1 or dot2 == -1:
        raise Error("jwt_verify: malformed token — expected 3 segments")

    var header_b64 = _slice(token, 0, dot1)
    var payload_b64 = _slice(token, dot1 + 1, dot2)
    var sig_b64 = _slice(token, dot2 + 1, token.byte_length())

    if header_b64 == "" or payload_b64 == "" or sig_b64 == "":
        raise Error("jwt_verify: malformed token — empty segment")

    # ── Verify signature ─────────────────────────────────────────
    var signing_input = header_b64 + "." + payload_b64
    var secret_bytes = _to_bytes(secret)
    var msg_bytes = _to_bytes(signing_input)
    var expected_sig = hmac_sha256(secret_bytes, msg_bytes)
    var expected_sig_b64 = base64url_encode(expected_sig)

    # Constant‑time comparison (length check first, then byte‑by‑byte
    # avoiding early exit).
    if sig_b64.byte_length() != expected_sig_b64.byte_length():
        raise Error("jwt_verify: invalid signature (length mismatch)")

    var sig_p = sig_b64.unsafe_ptr()
    var exp_p = expected_sig_b64.unsafe_ptr()
    var n = sig_b64.byte_length()
    var diff = UInt8(0)
    for i in range(n):
        diff |= sig_p[unsafe_offset=i] ^ exp_p[unsafe_offset=i]

    if diff != UInt8(0):
        raise Error("jwt_verify: invalid signature")

    # ── Decode payload JSON ──────────────────────────────────────
    var payload_json = _b64url_to_string(payload_b64)
    var json_mod = Python.import_module("json")
    var claims = json_mod.loads(payload_json)

    # ── Check expiration ─────────────────────────────────────────
    var exp_val = Python.int(claims["exp"])
    var now = _now_unix()
    if Int(py=exp_val) < now:
        raise Error("jwt_verify: token expired")

    return claims


# ── String helpers (inline — no allocations for common paths) ────────


@always_inline
def _find(s: String, ch: String, start: Int) -> Int:
    """Return the byte index of ``ch`` in ``s`` starting at
    ``start``, or -1 if not found."""
    var n = s.byte_length()
    var p = s.unsafe_ptr()
    # ``ch`` is always a single ASCII byte (".") for our use case.
    var target = Int(ch.unsafe_ptr()[unsafe_offset=0])
    var i = start
    while i < n:
        if Int(p[unsafe_offset=i]) == target:
            return i
        i += 1
    return -1


def _slice(s: String, start: Int, end: Int) -> String:
    """Return ``s[start:end]`` as a new String (byte-exact UTF-8)."""
    if start >= end:
        return ""
    return String(unsafe_from_utf8=s.as_bytes()[start:end])


def _b64url_to_string(b64: String) raises -> String:
    """Decode a base64url string (no padding) back to UTF-8.

    Uses flare's ``base64url_decode`` which returns ``List[UInt8]``
    and converts byte‑by‑byte to a Mojo ``String``.
    """
    var raw = base64url_decode(b64)
    return String(unsafe_from_utf8=Span[UInt8, _](raw))
