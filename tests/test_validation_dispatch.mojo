"""Tests for schema validation wired into the request dispatcher.

Covers the `app.<method>(..., schema=...)` path: the dispatcher validates
the JSON body before the handler runs, returns a 422 on failure, and
injects the validated field dict into `req.validated` on success.

Routes without a schema must behave exactly as before (back-compat).
"""

from std.collections import List, Dict

from nova import Nova, NovaRequest, Response
from nova.http.responses import json, text
from nova.validation import Schema, Field
from nova.testing.client import TestClient, body_text, body_json


# ── Assertion helpers ──────────────────────────────────────────────────


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def assert_equal(a: String, b: String, msg: String = "") raises:
    if a != b:
        var detail = msg if msg != "" else "assert_equal failed"
        raise Error(detail + ": '" + a + "' != '" + b + "'")


# ── Handlers ───────────────────────────────────────────────────────────


# Reads the injected `req.validated` dict — the whole point of wiring
# validation into the dispatcher vs calling Schema.validate() by hand.
def echo_validated(req: NovaRequest) raises -> Response:
    var name = req.validated["name"]
    return json('{"name":"' + name + '"}')


def plain_handler(req: NovaRequest) raises -> Response:
    return text("plain")


# ── Schema builders ────────────────────────────────────────────────────


def name_schema() raises -> Schema:
    var s = Schema()
    var name = Field.required()
    name.min_length(1)
    s.field("name", name)
    return s^


# ── Tests ──────────────────────────────────────────────────────────────


def test_valid_body_injects_validated() raises:
    var app = Nova()
    app.post("/items", echo_validated, schema=name_schema())
    var client = TestClient.from_app(app)
    var resp = client.request(
        "POST", "/items", List[UInt8](String('{"name":"widget"}').as_bytes())
    )
    assert_equal(String(resp.status), "200", "valid body should pass")
    assert_true(
        body_text(resp).find("widget") >= 0,
        "handler must see validated name",
    )


def test_invalid_body_returns_422_without_handler() raises:
    var app = Nova()
    app.post("/items", echo_validated, schema=name_schema())
    var client = TestClient.from_app(app)
    # Empty name violates min_length(1) -> 422 before handler runs.
    var resp = client.request(
        "POST", "/items", List[UInt8](String('{"name":""}').as_bytes())
    )
    assert_equal(String(resp.status), "422", "invalid body should be rejected")
    assert_true(
        body_text(resp).find("errors") >= 0,
        "422 body should carry errors[] extension",
    )


def test_missing_required_field_returns_422() raises:
    var app = Nova()
    app.post("/items", echo_validated, schema=name_schema())
    var client = TestClient.from_app(app)
    var resp = client.request(
        "POST", "/items", List[UInt8](String('{"other":"x"}').as_bytes())
    )
    assert_equal(String(resp.status), "422", "missing required field -> 422")


def test_malformed_json_returns_422() raises:
    var app = Nova()
    app.post("/items", echo_validated, schema=name_schema())
    var client = TestClient.from_app(app)
    var resp = client.request(
        "POST", "/items", List[UInt8](String('{not json').as_bytes())
    )
    assert_equal(String(resp.status), "422", "malformed JSON -> 422, not 500")


def test_route_without_schema_unchanged() raises:
    var app = Nova()
    app.post("/plain", plain_handler)
    var client = TestClient.from_app(app)
    var resp = client.request("POST", "/plain")
    assert_equal(String(resp.status), "200", "no-schema route must still work")
    assert_equal(body_text(resp), "plain", "no-schema handler output unchanged")


# ── Runner ─────────────────────────────────────────────────────────────


def main() raises:
    var tests = List[String]()
    tests.append("test_valid_body_injects_validated")
    tests.append("test_invalid_body_returns_422_without_handler")
    tests.append("test_missing_required_field_returns_422")
    tests.append("test_malformed_json_returns_422")
    tests.append("test_route_without_schema_unchanged")

    var passed = 0
    for i in range(len(tests)):
        var name = tests[i]
        try:
            if name == "test_valid_body_injects_validated":
                test_valid_body_injects_validated()
            elif name == "test_invalid_body_returns_422_without_handler":
                test_invalid_body_returns_422_without_handler()
            elif name == "test_missing_required_field_returns_422":
                test_missing_required_field_returns_422()
            elif name == "test_malformed_json_returns_422":
                test_malformed_json_returns_422()
            elif name == "test_route_without_schema_unchanged":
                test_route_without_schema_unchanged()
            else:
                raise Error("unknown test: " + name)
            print("PASS: " + name)
            passed += 1
        except e:
            print("FAIL: " + name + " — " + String(e))

    print("")
    print(String(passed) + "/" + String(len(tests)) + " tests passed")
    if passed != len(tests):
        raise Error("Some tests FAILED")
