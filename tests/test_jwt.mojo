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
from nova.security.jwt import jwt_create, jwt_verify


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
    var tampered = String(capacity=token.byte_length())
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
    var tampered = String(capacity=token.byte_length())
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
# Runner
# ═══════════════════════════════════════════════════════════════════════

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
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
