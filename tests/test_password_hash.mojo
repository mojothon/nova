"""``security/hash`` — the ``$nova-bcrypt$`` password format layer,
previously compile-only (the KDF underneath has its own suite).

A stored hash is a wire format: field widths, the round count, and
hex-ness are all parse contracts.  Verification answers "does this
password match" and refuses malformed records with ``False`` — never
by raising.
"""

from nova.security.hash import hash_password, verify_password
from nova.testing.check import check


def _is_hex(text: String) -> Bool:
    if text.byte_length() == 0:
        return False
    for i in range(text.byte_length()):
        var c = Int(text.unsafe_ptr()[unsafe_offset=i])
        if not ((c >= 48 and c <= 57) or (c >= 97 and c <= 102)):
            return False
    return True


def case_hash_format_shape() raises:
    var h = hash_password("correct horse battery staple")
    var parts = List[String]()
    var start = 0
    for i in range(h.byte_length()):
        if Int(h.unsafe_ptr()[unsafe_offset=i]) == 36:  # '$'
            parts.append(String(h[byte=start:i]))
            start = i + 1
    parts.append(String(h[byte=start:h.byte_length()]))
    check(h.find("$nova-bcrypt$") == 0, "the hash names its format")
    check(len(parts) == 5, "five dollar-separated fields, got " + String(len(parts)))
    check(parts[2] == "50", "the round count is written into the hash, got '" + parts[2] + "'")
    check(parts[3].byte_length() == 32, "16 salt bytes are 32 hex chars, got " + String(parts[3].byte_length()))
    check(parts[4].byte_length() == 64, "32 key bytes are 64 hex chars, got " + String(parts[4].byte_length()))
    check(_is_hex(parts[3]) and _is_hex(parts[4]), "salt and key are lowercase hex")

    var h2 = hash_password("correct horse battery staple")
    check(h != h2, "two hashes of the same password differ (fresh salt)")


def case_roundtrip_and_rejection() raises:
    var h = hash_password("s3cret-passw0rd!")
    check(verify_password("s3cret-passw0rd!", h), "the right password verifies")
    check(not verify_password("s3cret-passw0rd ", h), "a trailing space is a different password")
    check(not verify_password("S3CRET-PASSW0RD!", h), "case matters")
    check(not verify_password("", h), "an empty password is simply no")


def case_malformed_records_are_false() raises:
    """A malformed record is unverifiable, not an exception — the caller
    asked whether the password matches, not whether the row is pretty."""
    check(not verify_password("x", ""), "an empty record verifies nothing")
    check(not verify_password("x", "not-a-hash-at-all"), "an unknown format is no")
    check(not verify_password("x", "$nova-bcrypt$50$"), "a truncated record is no")
    check(
        not verify_password(
            "x", "$nova-bcrypt$50$abcd$0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        ),
        "a salt of the wrong width is no",
    )
    check(
        not verify_password(
            "x",
            "$nova-bcrypt$50$0123456789abcdef0123456789abcdef012345$0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        ),
        "an odd-length salt is no",
    )
    check(
        not verify_password(
            "x",
            "$nova-bcrypt$0$0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef$0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        ),
        "zero rounds is no",
    )
    check(
        not verify_password(
            "x",
            "$nova-bcrypt$-5$0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef$0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        ),
        "a negative round count is no",
    )



def main() raises:
    case_hash_format_shape()
    case_roundtrip_and_rejection()
    case_malformed_records_are_false()
    print("all password-hash cases passed")
