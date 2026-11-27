"""Unit tests for Nova JWT — HS256 creation and verification.

Validates:
- Token creation and successful verification
- Claims structure (sub, role, email, iat, exp)
- Expired token detection
- Tampered signature detection
- Wrong secret rejection
- Malformed token handling
- Token with near-expiry (not yet expired)
"""

from std.python import Python, PythonObject
from std.collections import List
from flare.crypto.hmac import hmac_sha256, base64url_encode
from nova.security.jwt import jwt_create, jwt_verify, jwt_verify_json


# ═══════════════════════════════════════════════════════════════════════
# Helpers
# ═══════════════════════════════════════════════════════════════════════

def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def assert_false(condition: Bool, msg: String = "") raises:
    if condition:
        var detail = msg if msg != "" else "assertion failed (expected false)"
        raise Error(detail)


# ═══════════════════════════════════════════════════════════════════════
# Test 1: Create token and verify it successfully
# ═══════════════════════════════════════════════════════════════════════

def test_create_and_verify() raises:
    var secret = "my-secret-key-for-testing-32b!"
    var token = jwt_create(secret, "42", "admin", "admin@test.com", 3600)
    
    # Token should be non-empty with 2 dots (header.payload.signature)
    assert_true(token.byte_length() > 20, "token should have reasonable length")
    
    var dot_count = 0
    var p = token.unsafe_ptr()
    for i in range(token.byte_length()):
        if chr(Int(p.unsafe_offset(i)[])) == ".":
            dot_count += 1
    assert_true(dot_count == 2, "JWT should have exactly 2 dots, got " + String(dot_count))
    
    # Verify should succeed and return claims dict
    var claims = jwt_verify(secret, token)
    assert_true(String(claims["sub"]) == "42", "sub claim mismatch")
    assert_true(String(claims["role"]) == "admin", "role claim mismatch")
    assert_true(String(claims["email"]) == "admin@test.com", "email claim mismatch")


# ═══════════════════════════════════════════════════════════════════════
# Test 2: Claims structure — all expected claims are present
# ═══════════════════════════════════════════════════════════════════════

def test_claims_structure() raises:
    var secret = "another-secret-key-32-bytes-long!!"
    var token = jwt_create(secret, "99", "user", "user@test.com", 7200)
    var claims = jwt_verify(secret, token)

    # Access each claim — KeyError if missing (test fails)
    _ = claims["sub"]
    _ = claims["role"]
    _ = claims["email"]
    _ = claims["iat"]
    _ = claims["exp"]

    # iat and exp should be numeric
    var iat_val = Python.int(claims["iat"])
    var exp_val = Python.int(claims["exp"])
    assert_true(Int(py=iat_val) > 0, "iat should be positive timestamp")
    assert_true(Int(py=exp_val) > Int(py=iat_val), "exp should be after iat")


# ═══════════════════════════════════════════════════════════════════════
# Test 3: Expired token raises Error
# ═══════════════════════════════════════════════════════════════════════

def test_expired_token() raises:
    var secret = "test-secret-32-bytes-xxxxxxxxxxxxx"
    # Create token with negative expiry (iat - 1), guaranteed already expired
    var token = jwt_create(secret, "1", "user", "e@t.com", -1)

    var caught = False
    try:
        _ = jwt_verify(secret, token)
    except e:
        caught = True
        assert_true("expired" in String(e), "error should mention expired")
        assert_true(String(e).startswith("jwt_verify:"), "verify errors carry the jwt_verify prefix")
    assert_true(caught, "expired token should raise Error")


# ═══════════════════════════════════════════════════════════════════════
# Test 4: Tampered signature — modified payload should fail verification
# ═══════════════════════════════════════════════════════════════════════

def test_tampered_signature() raises:
    var secret = "tamper-test-secret-key-32b-here!"
    var token = jwt_create(secret, "1", "admin", "a@b.com", 3600)
    
    # Replace the signature segment with garbage
    var dot2 = -1
    var dot1 = -1
    var tp = token.unsafe_ptr()
    for i in range(token.byte_length()):
        if chr(Int(tp.unsafe_offset(i)[])) == ".":
            if dot1 == -1:
                dot1 = i
            else:
                dot2 = i
                break
    
    # Tamper: flip first char of signature (XOR 1 guarantees a byte change —
    # a fixed "X" would collide with a signature whose first base64url char
    # happens to be "X", making the "tamper" a no-op ~1/64 of the time).
    var tampered = String(capacity_bytes=token.byte_length())
    for i in range(token.byte_length()):
        if i == dot2 + 1:
            tampered += chr(Int(tp.unsafe_offset(i)[]) ^ 1)  # flip signature byte
        else:
            tampered += chr(Int(tp.unsafe_offset(i)[]))
    
    var caught = False
    try:
        _ = jwt_verify(secret, tampered)
    except e:
        caught = True
        assert_true("signature" in String(e), "error should mention signature")
        assert_true(String(e).startswith("jwt_verify:"), "verify errors carry the jwt_verify prefix")
    assert_true(caught, "tampered token should raise Error")


# ═══════════════════════════════════════════════════════════════════════
# Test 5: Tampered payload (flipped character in middle)
# ═══════════════════════════════════════════════════════════════════════

def test_tampered_payload() raises:
    var secret = "payload-tamper-secret-key-32b!!"
    var token = jwt_create(secret, "42", "admin", "a@b.com", 3600)
    
    # Try to change "admin" to "xamin" by flipping first letter of payload
    # Strategy: modify a byte in the payload portion
    var dot1 = -1
    var dot2 = -1
    var tp = token.unsafe_ptr()
    for i in range(token.byte_length()):
        if chr(Int(tp.unsafe_offset(i)[])) == ".":
            if dot1 == -1:
                dot1 = i
            elif dot2 == -1:
                dot2 = i
    
    # Flip a byte in the payload (between first and second dot)
    var tampered = String(capacity_bytes=token.byte_length())
    for i in range(token.byte_length()):
        if i == dot1 + 3:  # somewhere in payload
            # XOR with 1 to flip one bit
            tampered += chr(Int(tp.unsafe_offset(i)[]) ^ 1)
        else:
            tampered += chr(Int(tp.unsafe_offset(i)[]))
    
    var caught = False
    try:
        _ = jwt_verify(secret, tampered)
    except e:
        caught = True
        assert_true("signature" in String(e), "error should mention signature")
        assert_true(String(e).startswith("jwt_verify:"), "verify errors carry the jwt_verify prefix")
    assert_true(caught, "tampered payload should invalidate signature")


# ═══════════════════════════════════════════════════════════════════════
# Test 6: Wrong secret fails verification
# ═══════════════════════════════════════════════════════════════════════

def test_wrong_secret() raises:
    var token = jwt_create("secret-alpha", "1", "user", "e@t.com", 3600)
    
    var caught = False
    try:
        _ = jwt_verify("secret-beta-different-key!", token)
    except e:
        caught = True
        assert_true("signature" in String(e), "error should mention signature")
        assert_true(String(e).startswith("jwt_verify:"), "verify errors carry the jwt_verify prefix")
    assert_true(caught, "wrong secret should raise Error")


# ═══════════════════════════════════════════════════════════════════════
# Test 7: Malformed token — not 3 segments
# ═══════════════════════════════════════════════════════════════════════

def test_malformed_token() raises:
    var secret = "malformed-test-secret-key!!!!!!"
    
    var caught = False
    try:
        _ = jwt_verify(secret, "not-a-jwt")
    except e:
        caught = True
        assert_true("malformed" in String(e), "error should mention malformed")
        assert_true(String(e).startswith("jwt_verify:"), "verify errors carry the jwt_verify prefix")
    assert_true(caught, "malformed token should raise Error")


# ═══════════════════════════════════════════════════════════════════════
# Test 8: Empty segments in token
# ═══════════════════════════════════════════════════════════════════════

def test_empty_segments() raises:
    var secret = "empty-segments-test-key-32bytes"

    # Token with empty payload: "header..signature"
    var caught = False
    try:
        _ = jwt_verify(secret, "header..signature")
    except e:
        caught = True
        assert_true("malformed" in String(e), "error should mention malformed, got: " + String(e))
        assert_true(String(e).startswith("jwt_verify:"), "verify errors carry the jwt_verify prefix")
    assert_true(caught, "empty segment should raise Error")


# ═══════════════════════════════════════════════════════════════════════
# Test 9: Token not yet expired should verify successfully
# ═══════════════════════════════════════════════════════════════════════

def test_not_expired_token_verifies() raises:
    var secret = "long-expiry-secret-key-32-bytes!"
    # Create token with very long expiry (1 year in seconds)
    var token = jwt_create(secret, "100", "viewer", "viewer@test.com", 365 * 86400)
    var claims = jwt_verify(secret, token)
    assert_true(String(claims["sub"]) == "100", "should verify long-expiry token")


# ═══════════════════════════════════════════════════════════════════════
# Test 10: Different tokens with same secret have different signatures
# ═══════════════════════════════════════════════════════════════════════

def test_different_tokens_differ() raises:
    var secret = "diff-tokens-secret-key-32bytes!"
    var token1 = jwt_create(secret, "1", "admin", "a@b.com", 3600)
    var token2 = jwt_create(secret, "2", "user", "c@d.com", 3600)
    
    assert_true(token1 != token2, "different claims should produce different tokens")


# ═══════════════════════════════════════════════════════════════════════
# Test 11: Special characters in claims are JSON-escaped on the wire
# ═══════════════════════════════════════════════════════════════════════

def test_special_char_claims_roundtrip() raises:
    """Special characters in claims must round-trip byte-exact.

    jwt_create builds the payload JSON by string concatenation.  A
    naive ``'"' + sub + '"'`` embedding turns a ``"`` / backslash /
    newline inside a claim into malformed payload JSON (breaking every
    real JWT consumer) or, worse, allows a crafted ``sub`` to smuggle
    an extra ``"role"`` claim.  jwt_verify round-trips through Python's
    ``json.loads``, so these claims must come back byte-exact.
    """
    var secret = "escape-test-secret-key-32-bytes!!"
    var user_id = '42"X\\Y'  # double quote + backslash
    var email = "admin+\"quoted\"@test.com\nline2\ttab"
    var token = jwt_create(secret, user_id, "user", email, 3600)

    # The payload segment must parse as JSON and come back byte-exact.
    var claims = jwt_verify(secret, token)
    assert_true(String(claims["sub"]) == user_id, "sub round-trips byte-exact")
    assert_true(String(claims["role"]) == "user", "role preserved")
    assert_true(String(claims["email"]) == email, "email round-trips byte-exact")

    # Claim-injection attempt: a sub that would smuggle "role":"admin".
    var evil = '1","role":"admin'
    var t2 = jwt_create(secret, evil, "user", "a@b.com", 3600)
    var c2 = jwt_verify(secret, t2)
    assert_true(String(c2["sub"]) == evil, "injected sub stays literal")
    assert_true(String(c2["role"]) == "user", "role cannot be smuggled via sub")


# ═══════════════════════════════════════════════════════════════════════
# Test 12: jwt_verify_json — the same verification, without Python
# ═══════════════════════════════════════════════════════════════════════


def _b64(s: String) raises -> String:
    var raw = List[UInt8]()
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        raw.append(p[unsafe_offset=i])
    return base64url_encode(raw)


def _forge_token(secret: String, payload_json: String) raises -> String:
    """Sign an arbitrary payload — for claim shapes jwt_create can't make."""
    var head = _b64('{"alg":"HS256","typ":"JWT"}')
    var body = _b64(payload_json)
    var signing = head + "." + body

    var secret_bytes = List[UInt8]()
    var sp = secret.unsafe_ptr()
    for i in range(secret.byte_length()):
        secret_bytes.append(sp[unsafe_offset=i])
    var msg_bytes = List[UInt8]()
    var mp = signing.unsafe_ptr()
    for i in range(signing.byte_length()):
        msg_bytes.append(mp[unsafe_offset=i])

    return signing + "." + base64url_encode(hmac_sha256(secret_bytes, msg_bytes))


comptime NBF_HELPER = "import hmac, hashlib, base64, json, time\ndef b64(b):\n    return base64.urlsafe_b64encode(b).rstrip(b'=').decode()\ndef make(secret, exp_delta, nbf_delta):\n    now = int(time.time())\n    h = b64(json.dumps({'alg': 'HS256', 'typ': 'JWT'}, separators=(',', ':')).encode())\n    p = b64(json.dumps({'sub': '1', 'role': 'user', 'email': 'a@b.c', 'iat': now, 'exp': now + exp_delta, 'nbf': now + nbf_delta}, separators=(',', ':')).encode())\n    s = b64(hmac.new(secret.encode(), (h + '.' + p).encode(), hashlib.sha256).digest())\n    return h + '.' + p + '.' + s\n"


def _token_with_nbf(secret: String, exp_delta: Int, nbf_delta: Int) raises -> String:
    """A real HS256 token signed in Python — nova must not care who signed."""
    var mk = Python.evaluate(
        "lambda src, sec, e, n: (lambda g: (exec(src, g), g['make'](sec, e, n))[1])({})"
    )
    return String(mk(NBF_HELPER, secret, exp_delta, nbf_delta))


def _accepted(secret: String, token: String, verify_nbf: Bool) -> Bool:
    var rejected = True
    try:
        var claims = jwt_verify(secret, token, verify_nbf)
        _ = claims
        rejected = False
    except:
        pass
    return not rejected


def test_nbf_is_enforced_by_default() raises:
    """``nbf`` is part of verification since 2.0, not an opt-in extra.

    A token that says "valid from tomorrow" used to be accepted today —
    ``exp`` was read, ``nbf`` was not. Both time claims are checked now;
    ``verify_nbf=False`` is the way back to the old behaviour.
    """
    var secret = "nbf-default-secret-key-32-bytes!!"

    var not_yet = _token_with_nbf(secret, 3600, 7200)
    assert_false(
        _accepted(secret, not_yet, True),
        "a token whose nbf is 2h in the future is rejected by default",
    )
    assert_true(
        _accepted(secret, not_yet, False),
        "verify_nbf=False is the way back to accepting it",
    )

    var started = _token_with_nbf(secret, 3600, -7200)
    assert_true(
        _accepted(secret, started, True),
        "control: a token whose nbf has passed still verifies",
    )

    var expired = _token_with_nbf(secret, -3600, -7200)
    assert_false(
        _accepted(secret, expired, True),
        "control: exp is still enforced — nbf did not replace it",
    )

    # The native flavour checks the same claim.
    var native_rejected = True
    try:
        _ = jwt_verify_json(secret, not_yet)
        native_rejected = False
    except:
        pass
    assert_true(native_rejected, "jwt_verify_json enforces nbf too")


def test_verify_json_native() raises:
    """``jwt_verify_json`` returns a ``json.Value`` and never touches Python.

    Same verification as ``jwt_verify`` (signature + exp), claims read with
    the native json API.  Two claim shapes are pinned: ``jwt_create`` writes
    ``exp`` as a string, tokens from elsewhere may carry a JSON number — and
    a token with no ``exp`` at all must raise a named error rather than
    panic on a missing key.
    """
    var secret = "native-json-secret-key-32-bytes!!"
    var token = jwt_create(secret, "42", "admin", "admin@test.com", 3600)

    var claims = jwt_verify_json(secret, token)
    assert_true(claims["sub"].string_value() == "42", "native: sub claim")
    assert_true(claims["role"].string_value() == "admin", "native: role claim")
    assert_true(
        claims["email"].string_value() == "admin@test.com", "native: email claim"
    )

    var caught = False
    try:
        _ = jwt_verify_json("another-secret-key-32-bytes!!", token)
    except e:
        caught = True
        assert_true(
            "signature" in String(e), "native: wrong secret mentions signature"
        )
    assert_true(caught, "native: wrong secret rejected")

    var stale = jwt_create(secret, "1", "user", "e@t.com", -1)
    caught = False
    try:
        _ = jwt_verify_json(secret, stale)
    except e:
        caught = True
        assert_true("expired" in String(e), "native: stale token mentions expired")
        assert_true(String(e).startswith("jwt_verify:"), "verify errors carry the jwt_verify prefix")
    assert_true(caught, "native: expired token rejected")

    var numeric = _forge_token(secret, '{"sub":"42","exp":9999999999}')
    var nclaims = jwt_verify_json(secret, numeric)
    assert_true(
        nclaims["sub"].string_value() == "42", "native: numeric exp accepted"
    )

    caught = False
    try:
        _ = jwt_verify_json(secret, _forge_token(secret, '{"sub":"42"}'))
    except e:
        caught = True
        # Name the whole phrase: indexing a missing key on a json.Value
        # aborts with "Key not found: exp", which is not the same error and
        # must not satisfy this check.
        assert_true(
            "no 'exp' claim" in String(e),
            "native: missing exp is a named error, not a panic",
        )
        assert_true(
            String(e).startswith("jwt_verify:"),
            "native missing-exp carries the verify prefix",
        )
    assert_true(caught, "native: token without exp rejected")


# ═══════════════════════════════════════════════════════════════════════
# Runner
# ═══════════════════════════════════════════════════════════════════════

def test_empty_secret_is_refused() raises:
    """An empty HMAC key is no key — signing and verifying both refuse it.

    Nothing stopped ``secret=""`` before: the docstring said ">= 32 bytes
    recommended" and the code checked nothing at all. A token signed with
    an empty key can be minted by anyone who knows the algorithm, so this
    is the one key rule worth enforcing in code rather than in prose.
    """
    var caught_create = False
    try:
        _ = jwt_create("", "1", "admin", "a@b.c", 3600)
    except e:
        caught_create = True
        assert_true("empty" in String(e), "create error should mention empty secret")
    assert_true(caught_create, "jwt_create with an empty secret should raise")

    var token = jwt_create(
        "test-secret-32-bytes-xxxxxxxxxxxxx", "1", "user", "e@t.com", 3600
    )
    var caught_verify = False
    try:
        _ = jwt_verify("", token)
    except e:
        caught_verify = True
        assert_true("empty" in String(e), "verify error should mention empty secret")
        assert_true(String(e).startswith("jwt_verify:"), "verify errors carry the jwt_verify prefix")
    assert_true(caught_verify, "jwt_verify with an empty secret should raise")

    # A real secret still works — the refusal must not swallow good keys.
    var claims = jwt_verify("test-secret-32-bytes-xxxxxxxxxxxxx", token)
    assert_true(String(claims["sub"]) == "1", "a real secret must still verify")
    print("[PASS] empty_secret_is_refused")


def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_create_and_verify")
    tests.append("test_claims_structure")
    tests.append("test_expired_token")
    tests.append("test_tampered_signature")
    tests.append("test_tampered_payload")
    tests.append("test_wrong_secret")
    tests.append("test_malformed_token")
    tests.append("test_empty_segments")
    tests.append("test_not_expired_token_verifies")
    tests.append("test_different_tokens_differ")
    tests.append("test_special_char_claims_roundtrip")
    tests.append("test_verify_json_native")
    tests.append("test_nbf_is_enforced_by_default")
    tests.append("test_empty_secret_is_refused")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_create_and_verify":
                test_create_and_verify()
            elif name == "test_claims_structure":
                test_claims_structure()
            elif name == "test_expired_token":
                test_expired_token()
            elif name == "test_tampered_signature":
                test_tampered_signature()
            elif name == "test_tampered_payload":
                test_tampered_payload()
            elif name == "test_wrong_secret":
                test_wrong_secret()
            elif name == "test_malformed_token":
                test_malformed_token()
            elif name == "test_empty_segments":
                test_empty_segments()
            elif name == "test_not_expired_token_verifies":
                test_not_expired_token_verifies()
            elif name == "test_different_tokens_differ":
                test_different_tokens_differ()
            elif name == "test_special_char_claims_roundtrip":
                test_special_char_claims_roundtrip()
            elif name == "test_verify_json_native":
                test_verify_json_native()
            elif name == "test_nbf_is_enforced_by_default":
                test_nbf_is_enforced_by_default()
            elif name == "test_empty_secret_is_refused":
                test_empty_secret_is_refused()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
