"""Tests for request-body validation (nova.validation).

Covers:
- Field builder: required / optional(default) / min_length / max_length /
  enum_values / of_type(string|int|float|bool)
- Schema.validate: present/absent fields, optional defaults, unknown fields
  ignored, non-object body rejection, type checks (int/float/bool),
  number-to-string coercion for string fields, null handling for
  required vs optional fields
- Error reporting: multiple errors collected, FastAPI-style 422
  error_response with {"detail": [{"loc": ["body", field], ...}]}
"""

from std.collections import List, Dict
from json.parser import loads

from nova.validation import Schema, Field, ValidationResult
from nova.validation.field import FieldConfig
from nova.testing.client import body_text


# ═══════════════════════════════════════════════════════════════════
#  Assertion helpers
# ═══════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def assert_equal(a: String, b: String, msg: String = "") raises:
    if a != b:
        var detail = msg if msg != "" else "assert_equal failed"
        raise Error(detail + ": '" + a + "' != '" + b + "'")


def _contains(haystack: String, needle: String) -> Bool:
    return haystack.find(needle) >= 0


def _expect_fail(result: ValidationResult, msg: String = "") raises:
    if result.is_ok():
        var detail = msg if msg != "" else "expected validation failure"
        raise Error(detail)


def _expect_ok(result: ValidationResult, msg: String = "") raises:
    if not result.is_ok():
        var detail = msg if msg != "" else "expected validation success"
        raise Error(detail)


# ═══════════════════════════════════════════════════════════════════
#  Presence / defaults
# ═══════════════════════════════════════════════════════════════════


def test_optional_missing_uses_default() raises:
    var s = Schema()
    var f = Field.optional("user")
    s.field("role", f)
    var result = s.validate(loads("{}"))
    _expect_ok(result, "optional missing -> ok")
    var data = result.unwrap()
    assert_equal(data["role"], "user")


def test_required_missing_rejected() raises:
    var s = Schema()
    var f = Field.required()
    s.field("name", f)
    var result = s.validate(loads("{}"))
    _expect_fail(result, "required missing -> fail")


def test_required_present_ok() raises:
    var s = Schema()
    var f = Field.required()
    s.field("name", f)
    var result = s.validate(loads("{\"name\": \"alice\"}"))
    _expect_ok(result, "required present -> ok")
    var data = result.unwrap()
    assert_equal(data["name"], "alice")


def test_non_object_body_rejected() raises:
    var s = Schema()
    var f = Field.required()
    s.field("name", f)
    var result = s.validate(loads("[1, 2, 3]"))
    _expect_fail(result, "array body -> fail")
    var resp = result.error_response()
    assert_true(resp.status == 422, "non-object -> 422")
    assert_true(_contains(body_text(resp), "_body"), "non-object error names _body")


def test_unknown_fields_ignored() raises:
    var s = Schema()
    var f = Field.required()
    s.field("name", f)
    var result = s.validate(
        loads("{\"name\": \"alice\", \"extra\": 1, \"another\": true}")
    )
    _expect_ok(result, "unknown fields ignored")
    var data = result.unwrap()
    assert_true("name" in data, "known field kept")
    assert_true(not ("extra" in data), "unknown field dropped")


# ═══════════════════════════════════════════════════════════════════
#  Length constraints
# ═══════════════════════════════════════════════════════════════════


def test_min_length_enforced() raises:
    var s = Schema()
    var f = Field.required()
    f.min_length(3)
    s.field("code", f)
    _expect_fail(s.validate(loads("{\"code\": \"ab\"}")), "too short -> fail")
    _expect_ok(s.validate(loads("{\"code\": \"abc\"}")), "exact min -> ok")


def test_max_length_enforced() raises:
    var s = Schema()
    var f = Field.required()
    f.max_length(3)
    s.field("code", f)
    _expect_fail(s.validate(loads("{\"code\": \"abcd\"}")), "too long -> fail")
    _expect_ok(s.validate(loads("{\"code\": \"abc\"}")), "exact max -> ok")


def test_length_error_message() raises:
    var s = Schema()
    var f = Field.required()
    f.min_length(3)
    s.field("code", f)
    var result = s.validate(loads("{\"code\": \"ab\"}"))
    _expect_fail(result)
    var resp = result.error_response()
    assert_true(_contains(body_text(resp), "must be at least 3 characters"), "min msg")
    assert_true(_contains(body_text(resp), "min_length"), "min type tag")


# ═══════════════════════════════════════════════════════════════════
#  Enum
# ═══════════════════════════════════════════════════════════════════


def _enum_schema() raises -> Schema:
    var s = Schema()
    var f = Field.optional("user")
    var vals = List[String]()
    vals.append("admin")
    vals.append("user")
    vals.append("viewer")
    f.enum_values(vals^)
    s.field("role", f)
    return s^


def test_enum_valid() raises:
    var s = _enum_schema()
    var result = s.validate(loads("{\"role\": \"admin\"}"))
    _expect_ok(result, "enum member -> ok")
    var data = result.unwrap()
    assert_equal(data["role"], "admin")


def test_enum_invalid_message() raises:
    var s = _enum_schema()
    var result = s.validate(loads("{\"role\": \"root\"}"))
    _expect_fail(result, "non-member -> fail")
    var resp = result.error_response()
    var body = body_text(resp)
    assert_true(_contains(body, "must be one of"), "enum msg prefix")
    # exact join contract: no leading separator between the prefix and
    # the first member — a flipped i > 0 renders "one of: , a, b"
    assert_true(
        _contains(body, "must be one of: admin, user, viewer"),
        "the member list joins with commas BETWEEN members only",
    )
    assert_true(_contains(body, "admin, user, viewer"), "enum lists members")
    assert_true(_contains(body, "enum"), "enum type tag")


# ═══════════════════════════════════════════════════════════════════
#  Type checks
# ═══════════════════════════════════════════════════════════════════


def test_field_descriptor_state_and_copy_semantics() raises:
    """The builder writes what the accessors read, and enum_vals hands
    out a **copy** — a caller mutating the returned list must not
    corrupt the field's own rule.

    The accessors are the seam Schema and the OpenAPI generator both
    read; if `enum_vals` returned the live list, one caller appending
    would silently widen every later validation of that field.
    """
    var f = FieldConfig.required()
    f.min_length(2)
    f.max_length(9)
    var roles = List[String]()
    roles.append("admin")
    roles.append("viewer")
    f.enum_values(roles^)
    f.of_type("string")

    assert_true(f.is_required(), "required() marks the field required")
    assert_true(f.min_len() == 2, "min_length is stored")
    assert_true(f.max_len() == 9, "max_length is stored")
    assert_true(f.default_val() == "", "a required field has no default")
    var vals = f.enum_vals()
    assert_true(len(vals) == 2, "both enum members come back")
    assert_true(vals[0] == "admin" and vals[1] == "viewer", "members keep order")

    # The copy: append to what we got, the field must not notice.
    vals.append("root")
    var again = f.enum_vals()
    assert_true(
        len(again) == 2,
        "mutating a returned list cannot widen the field, got "
        + String(len(again)),
    )

    var opt = FieldConfig.optional("guest")
    assert_true(not opt.is_required(), "optional() marks the field optional")
    assert_true(
        opt.default_val() == "guest",
        "optional carries its default verbatim",
    )
    assert_true(
        opt.min_len() == 0 and opt.max_len() == 0,
        "a fresh field has no length bounds",
    )

    var typed = FieldConfig.optional()
    typed.of_type("int")
    assert_true(typed.type_name == "int", "of_type overrides the default")
    assert_true(
        FieldConfig().type_name == "string",
        "the unconfigured type is string",
    )


def test_int_field_accepts_number() raises:
    var s = Schema()
    var f = Field.required()
    f.of_type("int")
    s.field("age", f)
    var result = s.validate(loads("{\"age\": 42}"))
    _expect_ok(result, "int value -> ok")
    var data = result.unwrap()
    assert_equal(data["age"], "42")


def test_int_field_rejects_string() raises:
    var s = Schema()
    var f = Field.required()
    f.of_type("int")
    s.field("age", f)
    var result = s.validate(loads("{\"age\": \"x\"}"))
    _expect_fail(result, "string for int -> fail")
    var resp = result.error_response()
    var body = body_text(resp)
    assert_true(_contains(body, "not an int"), "int msg")
    assert_true(_contains(body, "type_error"), "int type tag")


def test_float_field_accepts_number() raises:
    var s = Schema()
    var f = Field.required()
    f.of_type("float")
    s.field("score", f)
    var result = s.validate(loads("{\"score\": 3.14}"))
    _expect_ok(result, "float value -> ok")
    var data = result.unwrap()
    assert_equal(data["score"], "3.14")


def test_float_field_rejects_string() raises:
    var s = Schema()
    var f = Field.required()
    f.of_type("float")
    s.field("score", f)
    var result = s.validate(loads("{\"score\": \"x\"}"))
    _expect_fail(result, "string for float -> fail")
    assert_true(_contains(body_text(result.error_response()), "not a float"), "float msg")


def test_string_field_reads_number() raises:
    # Numbers coerced to their JSON text for string fields.
    var s = Schema()
    var f = Field.required()
    s.field("age", f)
    var result = s.validate(loads("{\"age\": 42}"))
    _expect_ok(result, "number for string field -> ok")
    var data = result.unwrap()
    assert_equal(data["age"], "42")


def test_bool_field() raises:
    var s = Schema()
    var f = Field.required()
    f.of_type("bool")
    s.field("flag", f)
    var result = s.validate(loads("{\"flag\": true}"))
    _expect_ok(result, "bool value -> ok")
    var data = result.unwrap()
    assert_equal(data["flag"], "true")


# ═══════════════════════════════════════════════════════════════════
#  Null handling
# ═══════════════════════════════════════════════════════════════════


def test_null_required_rejected() raises:
    var s = Schema()
    var f = Field.required()
    s.field("name", f)
    var result = s.validate(loads("{\"name\": null}"))
    _expect_fail(result, "null for required -> fail")
    var body = body_text(result.error_response())
    assert_true(_contains(body, "field required"), "null required msg")
    assert_true(_contains(body, "missing"), "null required type")


def test_null_optional_uses_default() raises:
    var s = Schema()
    var f = Field.optional("user")
    s.field("role", f)
    var result = s.validate(loads("{\"role\": null}"))
    _expect_ok(result, "null for optional -> default")
    var data = result.unwrap()
    assert_equal(data["role"], "user")


# ═══════════════════════════════════════════════════════════════════
#  Error reporting
# ═══════════════════════════════════════════════════════════════════


def test_multiple_errors_collected() raises:
    var s = Schema()
    var f1 = Field.required()
    s.field("name", f1)
    var f2 = Field.required()
    s.field("email", f2)
    var result = s.validate(loads("{}"))
    _expect_fail(result, "two missing required -> fail")
    var body = body_text(result.error_response())
    assert_true(_contains(body, "\"name\""), "first error present")
    assert_true(_contains(body, "\"email\""), "second error present")


def test_error_response_422_shape() raises:
    var s = Schema()
    var f = Field.required()
    s.field("name", f)
    var result = s.validate(loads("{}"))
    _expect_fail(result)
    var resp = result.error_response()
    assert_true(resp.status == 422, "status 422")
    var body = body_text(resp)
    assert_true(_contains(body, "\"detail\""), "detail key")
    assert_true(_contains(body, "\"loc\""), "loc key")
    assert_true(_contains(body, "\"body\""), "loc body prefix")
    assert_true(_contains(body, "\"msg\""), "msg key")
    assert_true(_contains(body, "\"type\""), "type key")
    assert_true(_contains(body, "field required"), "msg value")


def test_mixed_schema() raises:
    # A realistic schema combining every rule kind at once.
    var s = Schema()
    var name_f = Field.required()
    name_f.min_length(1)
    name_f.max_length(128)
    s.field("name", name_f)
    var role_f = Field.optional("user")
    var vals = List[String]()
    vals.append("admin")
    vals.append("user")
    vals.append("viewer")
    role_f.enum_values(vals^)
    s.field("role", role_f)
    var age_f = Field.required()
    age_f.of_type("int")
    s.field("age", age_f)

    var ok = s.validate(
        loads("{\"name\": \"alice\", \"age\": 30, \"junk\": true}")
    )
    _expect_ok(ok, "valid mixed body -> ok")
    var data = ok.unwrap()
    assert_equal(data["name"], "alice")
    assert_equal(data["role"], "user")
    assert_equal(data["age"], "30")

    _expect_fail(s.validate(loads("{\"name\": \"alice\"}")), "missing age -> fail")
    _expect_fail(
        s.validate(loads("{\"name\": \"alice\", \"age\": 30, \"role\": \"root\"}")),
        "bad enum -> fail",
    )
    _expect_fail(
        s.validate(loads("{\"name\": \"alice\", \"age\": \"old\"}")),
        "bad int -> fail",
    )


# ═══════════════════════════════════════════════════════════════════
#  main
# ═══════════════════════════════════════════════════════════════════


def test_error_response_detail_contract() raises:
    """The single-error ``detail`` branch of ``error_response``.

    Every existing test greps the whole body, so the msg lands in the
    ``errors`` extension member either way — dropping the ``len == 1``
    branch (the message ALSO going into top-level ``detail``) was
    unobservable.  RFC 9457 clients that render one line read
    ``detail``, so the contract is pinned exactly, both directions.
    """
    # exactly one error: its message IS the top-level detail
    var s1 = Schema()
    var f = Field.required()
    f.min_length(6)
    s1.field("password", f)
    var r1 = s1.validate(loads('{"password": "short"}'))
    var resp = r1.error_response()
    assert_true(resp.status == 422, "single error -> 422")
    var doc = loads(body_text(resp))
    # and the errors member keeps the full shape: loc = ["body", field]
    var err0 = doc["errors"][0]
    var detail = doc["detail"].string_value()
    assert_true(
        detail == err0["msg"].string_value() and detail.byte_length() > 0,
        "the top-level detail IS the single error's message: got '" + detail
        + "'",
    )
    var loc0 = err0["loc"][0].string_value()
    var loc1 = err0["loc"][1].string_value()
    assert_true(
        loc0 == "body" and loc1 == "password",
        "loc is [body, field]: got [" + loc0 + ", " + loc1 + "]",
    )
    assert_true(err0["type"].string_value().byte_length() > 0,
                "the type is present")

    # two errors: NO top-level detail (empty detail is not emitted) —
    # a mutant with >= 1 would leak the first message there.
    var s2 = Schema()
    var f2 = Field.required()
    f2.min_length(6)
    s2.field("password", f2)
    var f3 = Field.required()
    f3.min_length(1)
    s2.field("name", f3)
    var r2 = s2.validate(loads('{"password": "short", "name": ""}'))
    var resp2 = r2.error_response()
    assert_true(resp2.status == 422, "two errors -> 422")
    var raw2 = body_text(resp2)
    assert_true(
        raw2.find('"detail"') == -1,
        "two errors leave the top-level detail out: " + raw2,
    )
    var doc2 = loads(raw2)
    assert_true(
        doc2["errors"][1]["loc"][1].string_value() == "name",
        "the second error names its field in the errors member",
    )


def main() raises:
    var tests = List[String]()
    tests.append("test_error_response_detail_contract")
    tests.append("test_optional_missing_uses_default")
    tests.append("test_required_missing_rejected")
    tests.append("test_required_present_ok")
    tests.append("test_non_object_body_rejected")
    tests.append("test_unknown_fields_ignored")
    tests.append("test_min_length_enforced")
    tests.append("test_max_length_enforced")
    tests.append("test_length_error_message")
    tests.append("test_enum_valid")
    tests.append("test_enum_invalid_message")
    tests.append("test_int_field_accepts_number")
    tests.append("test_int_field_rejects_string")
    tests.append("test_float_field_accepts_number")
    tests.append("test_float_field_rejects_string")
    tests.append("test_string_field_reads_number")
    tests.append("test_bool_field")
    tests.append("test_null_required_rejected")
    tests.append("test_null_optional_uses_default")
    tests.append("test_multiple_errors_collected")
    tests.append("test_error_response_422_shape")
    tests.append("test_mixed_schema")
    tests.append("test_field_descriptor_state_and_copy_semantics")

    var passed = 0
    var total = len(tests)
    for i in range(total):
        var name = tests[i]
        try:
            if name == "test_error_response_detail_contract":
                test_error_response_detail_contract()
            elif name == "test_optional_missing_uses_default":
                test_optional_missing_uses_default()
            elif name == "test_required_missing_rejected":
                test_required_missing_rejected()
            elif name == "test_required_present_ok":
                test_required_present_ok()
            elif name == "test_non_object_body_rejected":
                test_non_object_body_rejected()
            elif name == "test_unknown_fields_ignored":
                test_unknown_fields_ignored()
            elif name == "test_min_length_enforced":
                test_min_length_enforced()
            elif name == "test_max_length_enforced":
                test_max_length_enforced()
            elif name == "test_length_error_message":
                test_length_error_message()
            elif name == "test_enum_valid":
                test_enum_valid()
            elif name == "test_enum_invalid_message":
                test_enum_invalid_message()
            elif name == "test_int_field_accepts_number":
                test_int_field_accepts_number()
            elif name == "test_int_field_rejects_string":
                test_int_field_rejects_string()
            elif name == "test_float_field_accepts_number":
                test_float_field_accepts_number()
            elif name == "test_float_field_rejects_string":
                test_float_field_rejects_string()
            elif name == "test_string_field_reads_number":
                test_string_field_reads_number()
            elif name == "test_bool_field":
                test_bool_field()
            elif name == "test_null_required_rejected":
                test_null_required_rejected()
            elif name == "test_null_optional_uses_default":
                test_null_optional_uses_default()
            elif name == "test_multiple_errors_collected":
                test_multiple_errors_collected()
            elif name == "test_error_response_422_shape":
                test_error_response_422_shape()
            elif name == "test_mixed_schema":
                test_mixed_schema()
            elif name == "test_field_descriptor_state_and_copy_semantics":
                test_field_descriptor_state_and_copy_semantics()
            else:
                raise Error("unknown test: " + name)
            print("PASS: " + name)
            passed += 1
        except e:
            print("FAIL: " + name + " — " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed != total:
        raise Error("Some tests FAILED")
