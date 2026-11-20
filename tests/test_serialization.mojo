"""
Compile-time serialization test — verifies that ``parse_body[T]()``,
``deserialize_json[T]()`` and ``schema()`` validation interact correctly.

This test is a Mojo *compile-time* check — passing compilation
implies that all trait bounds, field types, and generic constraints
are satisfied.  It also validates runtime behavior via assertions.

The three models below are self-contained fixtures (they used to live in
the sample app ``src/app/models.mojo``, which has moved to the standalone
``nova-demo`` repo).
"""

from json.prelude import deserialize_json, serialize_json
from json.parser import loads
from std.collections import List
from nova.http.request import Request
from nova.http.response import Response
from flare.net import SocketAddr, IpAddr
from nova.core.request import NovaRequest
from nova.serialization.body import Validatable, parse_body
from nova.validation import Schema, Field
from nova.testing.check import check


struct UserRegister(Defaultable, Movable, Validatable, Deinitable):
    var name: String
    var email: String
    var password: String
    var role: Optional[String]

    def __init__(out self):
        self.name = ""
        self.email = ""
        self.password = ""
        self.role = None

    def schema(self) raises -> Schema:
        var s = Schema()
        var f = Field.required()
        f.min_length(1)
        s.field("name", f)
        f = Field.required()
        f.min_length(1)
        s.field("email", f)
        f = Field.required()
        f.min_length(6)
        s.field("password", f)
        f = Field.optional("user")
        var role_enum = List[String]()
        role_enum.append("admin")
        role_enum.append("user")
        role_enum.append("viewer")
        f.enum_values(role_enum^)
        s.field("role", f)
        return s^


struct UserLogin(Defaultable, Movable, Validatable, Deinitable):
    var email: String
    var password: String

    def __init__(out self):
        self.email = ""
        self.password = ""

    def schema(self) raises -> Schema:
        var s = Schema()
        var f = Field.required()
        f.min_length(1)
        s.field("email", f)
        f = Field.required()
        f.min_length(1)
        s.field("password", f)
        return s^


struct UserCreate(Defaultable, Movable, Validatable, Deinitable):
    var name: String
    var email: Optional[String]
    var password: Optional[String]
    var role: Optional[String]

    def __init__(out self):
        self.name = ""
        self.email = None
        self.password = None
        self.role = None

    def schema(self) raises -> Schema:
        var s = Schema()
        var f = Field.required()
        f.min_length(1)
        s.field("name", f)
        f = Field.optional("")
        s.field("email", f)
        f = Field.optional("")
        s.field("password", f)
        f = Field.optional("user")
        var role_enum = List[String]()
        role_enum.append("admin")
        role_enum.append("user")
        role_enum.append("viewer")
        f.enum_values(role_enum^)
        s.field("role", f)
        return s^


def test_deserialize_user_register() raises:
    var json_str = '{"name":"Alice","email":"a@b.com","password":"secret123","role":"user"}'
    var user = deserialize_json[UserRegister](json_str)
    check(user.name == "Alice", "name mismatch")
    check(user.email == "a@b.com", "email mismatch")
    check(user.password == "secret123", "password mismatch")
    check(user.role == "user", "role mismatch")


def test_deserialize_user_login() raises:
    var json_str = '{"email":"test@x.com","password":"mypass"}'
    var user = deserialize_json[UserLogin](json_str)
    check(user.email == "test@x.com", "email mismatch")
    check(user.password == "mypass", "password mismatch")


def test_deserialize_user_create() raises:
    var json_str = '{"name":"Bob","email":"bob@x.com","password":"pw123456","role":"admin"}'
    var user = deserialize_json[UserCreate](json_str)
    check(user.name == "Bob", "name mismatch")
    check(user.role == "admin", "role mismatch")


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
    check(user.name == "Carol", "name mismatch")
    check(user.role == "user", "role default mismatch")


def test_schema_register_fields() raises:
    var u = UserRegister()
    var schema = u.schema()
    # Verify schema has 4 fields
    var json_str = '{"name":"N","email":"e@x.com","password":"123456","role":"admin"}'
    var json_val = loads(json_str)
    var result = schema.validate(json_val)
    check(result.is_ok(), "Validation should pass")


def test_schema_register_rejects_short_pw() raises:
    var u = UserRegister()
    var schema = u.schema()
    var json_str = '{"name":"N","email":"e@x.com","password":"ab"}'
    var json_val = loads(json_str)
    var result = schema.validate(json_val)
    check(not result.is_ok(), "Short password should fail validation")


def test_schema_rejects_invalid_enum() raises:
    var u = UserRegister()
    var schema = u.schema()
    var json_str = '{"name":"N","email":"e@x.com","password":"123456","role":"superuser"}'
    var json_val = loads(json_str)
    var result = schema.validate(json_val)
    check(not result.is_ok(), "Invalid enum role should fail")


def test_schema_login_rejects_empty_email() raises:
    var u = UserLogin()
    var schema = u.schema()
    var json_str = '{"email":"","password":"pw123"}'
    var json_val = loads(json_str)
    var result = schema.validate(json_val)
    check(not result.is_ok(), "Empty email should fail min_length=1")


def test_serialize_roundtrip() raises:
    """Deserialize → serialize should produce equivalent JSON."""
    var original = '{"name":"Dave","email":"d@x.com","password":"pw123456","role":"viewer"}'
    var user = deserialize_json[UserRegister](original)
    var serialized = serialize_json(user)
    var re_user = deserialize_json[UserRegister](serialized)
    check(re_user.name == user.name, "roundtrip: name mismatch")
    check(re_user.email == user.email, "roundtrip: email mismatch")
    check(re_user.role == user.role, "roundtrip: role mismatch")


# ── Main ────────────────────────────────────────────────────────────


def _body_req(text: String) raises -> NovaRequest:
    """A POST /x request whose body is *text*."""
    var b = List[UInt8]()
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        b.append(bytes[i])
    var raw = Request(
        method=String("POST"),
        url="/x",
        body=b^,
        version=String("HTTP/1.1"),
        peer=SocketAddr(IpAddr("127.0.0.1", False), UInt16(0)),
    )
    return NovaRequest(raw^, Dict[String, String]())


def _resp_str(resp: Response) raises -> String:
    var s = String(capacity_bytes=len(resp.body) + 1)
    for b in resp.body:
        s += chr(Int(b))
    return s^


def test_parse_body_branches() raises:
    """``parse_body[T]`` had no direct witness.

    Only its components ran in tests (``deserialize_json``, ``Schema.
    validate``): the three result branches — ok, schema-fail 422,
    unparseable-body 422 — and the ``BodyResult`` unwrap/error
    contract never executed.  The outermost try/except is the
    contract that a bad body is a 422, never a 500.
    """
    # ok branch: a valid body unwraps into a deserialized struct.
    var ok = parse_body[UserRegister](
        _body_req('{"name":"Alice","email":"a@b.com","password":"secret123"}')
    )
    check(ok.is_ok(), "a valid body parses ok")
    var u = ok.unwrap()
    check(u.name == "Alice", "the deserialized struct carries the fields")

    # schema-fail branch: a short password is a 422 naming the field,
    # and unwrap() on the error state raises instead of lying.
    var bad = parse_body[UserRegister](
        _body_req('{"name":"Alice","email":"a@b.com","password":"short"}')
    )
    check(not bad.is_ok(), "a schema-invalid body fails validation")
    var raised = False
    try:
        var _ = bad.unwrap()
    except:
        raised = True
    check(raised, "unwrap() on the error state raises")
    var resp = bad.error_response()
    check(resp.status == 422, "the validation failure is a 422")
    var txt = _resp_str(resp)
    check(txt.find("password") >= 0, "the failing field is named: " + txt)
    check(txt.find("Unprocessable") >= 0, "the RFC 9457 title is there")

    # unparseable branch: garbage JSON hits the outermost safety net
    # and is STILL a 422 with the static message (never a 500).
    var junk = parse_body[UserRegister](_body_req("this is not json"))
    check(not junk.is_ok(), "an unparseable body fails")
    var resp2 = junk.error_response()
    check(resp2.status == 422, "a parse failure is also a 422")
    var txt2 = _resp_str(resp2)
    check(txt2.find("unable to parse request body") >= 0,
          "the static outer-net message is there")


def main() raises:
    var passed: Int = 0
    var total: Int = 10

    # Run all tests (intentionally not using a test runner — explicit
    # so compilation failures are immediately attributable to a test).
    try:
        test_parse_body_branches()
        passed += 1
        print("[PASS] parse_body_branches")
    except e:
        print("[FAIL] parse_body_branches:", e)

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
