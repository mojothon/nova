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
from json.prelude import loads, dumps, Value
from std.python import Python, PythonObject

from nova.core.clock import wall_clock_s
from nova.core.json_escape import json_escape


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
    """Escape ``s`` for embedding inside a JSON string literal.

    Delegates to :func:`nova.core.json_escape.json_escape`: the
    hand-rolled version here rebuilt the string one byte at a time with
    ``chr``, which re-encoded non-ASCII — a ``sub`` or ``email`` claim
    containing ``é`` landed in the token as ``Ã©``, i.e. the token
    carried a different claim value than the one that was signed
    into it.

    Byte-exact for UTF-8 input: only ASCII specials are rewritten,
    multi-byte sequences pass through untouched.
    """
    return json_escape(s)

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
    # An empty HMAC key is not a weak key, it is no key at all: anyone who
    # knows the algorithm can mint a token this server will accept. Refuse
    # it at both ends — signing (here) and verifying (_verified_claims).
    if secret.byte_length() == 0:
        raise Error(
            "jwt_create: secret must not be empty (an empty HMAC key lets"
            " anyone forge a token)"
        )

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


def jwt_verify(
    secret: String, token: String, verify_nbf: Bool = True
) raises -> PythonObject:
    """Verify a HS256 JWT and return the claims dictionary.

    This is the Python-object flavour: the claims come back as a Python
    ``dict``.  :func:`jwt_verify_json` does the same verification and
    returns a ``json.Value`` instead — no Python on the request path.

    Args:
        secret: Shared secret key.
        token: Compact JWT string.
        verify_nbf: Enforce the ``nbf`` ("not before") claim — a token
            whose ``nbf`` lies in the future is rejected instead of
            accepted. On by default since 2.0: a token that says "valid
            from tomorrow" is not valid today, and accepting it early is
            the whole point of the claim. Pass ``False`` to go back to
            checking ``exp`` alone.

    Returns:
        A Python ``dict`` with keys ``sub``, ``role``, ``iat``,
        ``exp`` (all strings — convert ``iat`` / ``exp`` with
        ``Python.int(d["iat"])`` if needed).

    Raises:
        Error: Token expired, signature invalid, malformed, or (by
            default) not yet valid.

    Verification steps:
    1. Split token into 3 parts.
    2. Recompute HMAC-SHA256 of ``header.payload``.
    3. Constant-time compare signature.
    4. Check ``exp`` claim against current time.
    5. Check ``nbf`` claim against current time — unless
       ``verify_nbf=False``.
    """
    var claims = _verified_claims(secret, token, verify_nbf)
    # One Python call (the old path was four: import + loads + getitem +
    # int).  The dict is rebuilt from the already-parsed Value.
    return Python.import_module("json").loads(dumps(claims))


def jwt_verify_json(
    secret: String, token: String, verify_nbf: Bool = True
) raises -> Value:
    """Verify a HS256 JWT and return the claims as a ``json.Value``.

    Same verification as :func:`jwt_verify` — three segments, HMAC-SHA256
    compared in constant time, ``exp`` and ``nbf`` checked against the
    clock — but nothing here touches Python, which matters on a
    per-request path.

    Read claims with the ``json`` API::

        var claims = jwt_verify_json(secret, token)
        var user = claims["sub"].string_value()

    Args:
        secret: Shared secret key.
        token: Compact JWT string.
        verify_nbf: Enforce the ``nbf`` claim (see :func:`jwt_verify`).
            On by default since 2.0; ``False`` checks ``exp`` alone.

    Raises:
        Error: Token expired, signature invalid, malformed, or not yet
            valid.
    """
    return _verified_claims(secret, token, verify_nbf)


def _verified_claims(
    secret: String, token: String, verify_nbf: Bool = True
) raises -> Value:
    """Verify signature and expiry; return the payload as a ``json.Value``.

    ``nbf`` is checked unless the caller passed ``verify_nbf=False``.
    """
    # Same refusal as in ``jwt_create``, from the verifying side: without
    # it a deployment configured with an empty secret accepts tokens that
    # anyone can forge.
    if secret.byte_length() == 0:
        raise Error(
            "jwt_verify: secret must not be empty (an empty HMAC key lets"
            " anyone forge a token)"
        )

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

    # ── Decode payload JSON (Mojo json, not Python's) ────────────
    var payload_json = _b64url_to_string(payload_b64)
    var claims = loads(payload_json)

    # ── Check expiration ─────────────────────────────────────────
    if _expiry_of(claims) < _now_unix():
        raise Error("jwt_verify: token expired")

    # ── Check not-before (only when asked) ────────────────────────
    # Absent ``nbf`` means "valid from the beginning", so only a present
    # and future one is a rejection.
    if verify_nbf and _has_claim(claims, "nbf"):
        if _claim_epoch(claims, "nbf") > _now_unix():
            raise Error("jwt_verify: token not yet valid (nbf in the future)")

    return claims^


# ── Claim helpers (native JSON) ─────────────────────────────────────


def _has_claim(claims: Value, key: String) -> Bool:
    """Whether ``key`` is present — indexing a missing key panics, so ask first."""
    var keys = claims.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def _epoch_seconds(text: String) raises -> Int:
    """Parse a signed decimal integer, tolerating ``1700000000.0``."""
    var p = text.unsafe_ptr()
    var n = text.byte_length()
    var i = 0
    var negative = False
    if n > 0 and p[unsafe_offset=0] == 45:  # '-'
        negative = True
        i = 1
    var value = 0
    var seen = False
    while i < n:
        var b = p[unsafe_offset=i]
        if b == 46:  # '.' — a JSON number that kept its fraction
            break
        if b < 48 or b > 57:
            raise Error("jwt_verify: 'exp' is not a number ('" + text + "')")
        value = value * 10 + Int(b - 48)
        seen = True
        i += 1
    if not seen:
        raise Error("jwt_verify: 'exp' is not a number ('" + text + "')")
    return -value if negative else value


def _claim_epoch(claims: Value, key: String) raises -> Int:
    """Numeric claim *key* in epoch seconds.

    ``jwt_create`` writes numeric claims as strings; tokens from elsewhere
    may carry a JSON number — both are accepted.
    """
    var v = claims[key]
    var text = v.string_value() if v.is_string() else dumps(v)
    return _epoch_seconds(text)


def _expiry_of(claims: Value) raises -> Int:
    """The ``exp`` claim in epoch seconds."""
    if not _has_claim(claims, "exp"):
        raise Error("jwt_verify: token has no 'exp' claim")
    return _claim_epoch(claims, "exp")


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
