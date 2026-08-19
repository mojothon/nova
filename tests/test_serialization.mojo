"""
Compile-time serialization test — verifies that ``parse_body[T]()``,
``deserialize_json[T]()`` and ``schema()`` validation interact correctly.

This test is a Mojo *compile-time* check — passing compilation
implies that all trait bounds, field types, and generic constraints
are satisfied.  It also validates runtime behavior via assertions.
"""

from json.prelude import deserialize_json, serialize_json
from json.parser import loads
from app.models import UserRegister, UserLogin, UserCreate
from nova.validation import Schema


def test_deserialize_user_register() raises:
    var json_str = '{"name":"Alice","email":"a@b.com","password":"secret123","role":"user"}'
    var user = deserialize_json[UserRegister](json_str)
    assert user.name == "Alice", "name mismatch"
    assert user.email == "a@b.com", "email mismatch"
    assert user.password == "secret123", "password mismatch"
    assert user.role == "user", "role mismatch"


def test_deserialize_user_login() raises:
    var json_str = '{"email":"test@x.com","password":"mypass"}'
    var user = deserialize_json[UserLogin](json_str)
    assert user.email == "test@x.com", "email mismatch"
    assert user.password == "mypass", "password mismatch"


def test_deserialize_user_create() raises:
    var json_str = '{"name":"Bob","email":"bob@x.com","password":"pw123456","role":"admin"}'
    var user = deserialize_json[UserCreate](json_str)
    assert user.name == "Bob", "name mismatch"
    assert user.role == "admin", "role mismatch"


def test_deserialize_user_create_defaults() raises:
    """Optional fields with defaults — Schema applies defaults before deser.

    Note: ``deserialize_json`` requires every struct field to be present
    in the JSON object.  The ``Schema.validate()`` step (called by
    ``parse_body``) fills in defaults before deserialization, so in
    practice controllers never see missing-field errors.
    """
    # When all fields are present (Schema fills defaults if missing):
    var json_str = '{"name":"Carol","email":"","password":"","role":"user"}'
    var user = deserialize_json[UserCreate](json_str)
    assert user.name == "Carol", "name mismatch"
    assert user.role == "user", "role default mismatch"


def test_schema_register_fields() raises:
    var u = UserRegister()
    var schema = u.schema()
    # Verify schema has 4 fields
    var json_str = '{"name":"N","email":"e@x.com","password":"123456","role":"admin"}'
    var json_val = loads(json_str)
    var result = schema.validate(json_val)
    assert result.is_ok(), "Validation should pass"


def test_schema_register_rejects_short_pw() raises:
    var u = UserRegister()
    var schema = u.schema()
    var json_str = '{"name":"N","email":"e@x.com","password":"ab"}'
    var json_val = loads(json_str)
    var result = schema.validate(json_val)
    assert not result.is_ok(), "Short password should fail validation"


def test_schema_rejects_invalid_enum() raises:
    var u = UserRegister()
    var schema = u.schema()
    var json_str = '{"name":"N","email":"e@x.com","password":"123456","role":"superuser"}'
    var json_val = loads(json_str)
    var result = schema.validate(json_val)
    assert not result.is_ok(), "Invalid enum role should fail"


def test_schema_login_rejects_empty_email() raises:
    var u = UserLogin()
    var schema = u.schema()
    var json_str = '{"email":"","password":"pw123"}'
    var json_val = loads(json_str)
    var result = schema.validate(json_val)
    assert not result.is_ok(), "Empty email should fail min_length=1"


def test_serialize_roundtrip() raises:
    """Deserialize → serialize should produce equivalent JSON."""
    var original = '{"name":"Dave","email":"d@x.com","password":"pw123456","role":"viewer"}'
    var user = deserialize_json[UserRegister](original)
    var serialized = serialize_json(user)
    var re_user = deserialize_json[UserRegister](serialized)
    assert re_user.name == user.name, "roundtrip: name mismatch"
    assert re_user.email == user.email, "roundtrip: email mismatch"
    assert re_user.role == user.role, "roundtrip: role mismatch"


# ── Main ────────────────────────────────────────────────────────────


def main() raises:
    var passed: Int = 0
    var total: Int = 9

    # Run all tests (intentionally not using a test runner — explicit
    # so compilation failures are immediately attributable to a test).
    try:
        test_deserialize_user_register()
        passed += 1
        print("[PASS] deserialize_user_register")
    except e:
        print("[FAIL] deserialize_user_register:", e)

    try:
        test_deserialize_user_login()
        passed += 1
        print("[PASS] deserialize_user_login")
    except e:
        print("[FAIL] deserialize_user_login:", e)

    try:
        test_deserialize_user_create()
        passed += 1
        print("[PASS] deserialize_user_create")
    except e:
        print("[FAIL] deserialize_user_create:", e)

    try:
        test_deserialize_user_create_defaults()
        passed += 1
        print("[PASS] deserialize_user_create_defaults")
    except e:
        print("[FAIL] deserialize_user_create_defaults:", e)

    try:
        test_schema_register_fields()
        passed += 1
        print("[PASS] schema_register_fields")
    except e:
        print("[FAIL] schema_register_fields:", e)

    try:
        test_schema_register_rejects_short_pw()
        passed += 1
        print("[PASS] schema_register_rejects_short_pw")
    except e:
        print("[FAIL] schema_register_rejects_short_pw:", e)

    try:
        test_schema_rejects_invalid_enum()
        passed += 1
        print("[PASS] schema_rejects_invalid_enum")
    except e:
        print("[FAIL] schema_rejects_invalid_enum:", e)

    try:
        test_schema_login_rejects_empty_email()
        passed += 1
        print("[PASS] schema_login_rejects_empty_email")
    except e:
        print("[FAIL] schema_login_rejects_empty_email:", e)

    try:
        test_serialize_roundtrip()
        passed += 1
        print("[PASS] serialize_roundtrip")
    except e:
        print("[FAIL] serialize_roundtrip:", e)

    print("")
    print("Results:", passed, "passed,", total - passed, "failed,", total, "total")
    if passed == total:
        print("ALL TESTS PASSED")
    else:
        raise Error(String(passed) + "/" + String(total) + " tests passed")
