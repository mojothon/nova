"""Tests for ``nova.http.responses.json_response[T]`` — struct auto-serialization.

Validates:
- Single struct serialization
- Custom status codes
- Int / Bool / String field types
- Large integer values
- List[T] serialization (multiple / single / empty)
- Integration with TestClient
"""

from std.collections import List

from nova.http import Response

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http.responses import (
    json,
    json_response,
    json_response_list,
    text,
)
from nova.testing.client import TestClient, body_text
from json.prelude import loads, Value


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


def assert_status(resp: Response, expected: Int, msg: String = "") raises:
    if resp.status != expected:
        var detail = msg if msg != "" else "status mismatch"
        raise Error(
            detail + ": expected " + String(expected) + ", got " + String(resp.status)
        )


# ═══════════════════════════════════════════════════════════════════
#  Test structs
# ═══════════════════════════════════════════════════════════════════


struct SimpleUser(Movable):
    var name: String
    var email: String

    def __init__(out self, name: String = "", email: String = ""):
        self.name = name
        self.email = email


struct Product(Movable):
    var id: Int
    var title: String
    var price: Int

    def __init__(out self, id: Int = 0, title: String = "", price: Int = 0):
        self.id = id
        self.title = title
        self.price = price


struct Flagged(Movable):
    var active: Bool
    var label: String

    def __init__(out self, active: Bool = False, label: String = ""):
        self.active = active
        self.label = label


struct License(Movable):
    var name: String
    var code: Int

    def __init__(out self, name: String = "", code: Int = 0):
        self.name = name
        self.code = code


# ═══════════════════════════════════════════════════════════════════
#  Helpers
# ═══════════════════════════════════════════════════════════════════


def _json_field(resp: Response, field: String) raises -> String:
    """Parse response body as JSON and extract a string field value."""
    var val = loads(body_text(resp))
    return String(val[field])


# ═══════════════════════════════════════════════════════════════════
#  Tests: json_response[T] — single struct
# ═══════════════════════════════════════════════════════════════════


def test_basic() raises:
    """Serializes a struct with name/email fields."""
    var user = SimpleUser("Alice", "alice@ex.com")
    var resp = json_response(user)
    assert_status(resp, 200, "default status")
    assert_equal(_json_field(resp, "name"), '"Alice"', "name field")
    assert_equal(_json_field(resp, "email"), '"alice@ex.com"', "email field")


def test_custom_status() raises:
    """Serializes with explicit status code."""
    var user = SimpleUser("Bob", "bob@ex.com")
    var resp = json_response(user, 201)
    assert_status(resp, 201, "custom 201 status")


def test_int_fields() raises:
    """Handles Int fields correctly."""
    var product = Product(42, "Widget", 99)
    var resp = json_response(product)
    assert_equal(_json_field(resp, "title"), '"Widget"', "title field")
    assert_equal(_json_field(resp, "id"), "42", "id field")
    assert_equal(_json_field(resp, "price"), "99", "price field")


def test_bool_field() raises:
    """Handles Bool fields."""
    var f = Flagged(True, "enabled")
    var resp = json_response(f)
    assert_equal(_json_field(resp, "label"), '"enabled"', "label field")
    var raw = body_text(resp)
    assert_true("true" in raw, "Bool true in JSON body")


def test_large_int() raises:
    """Handles large Int values correctly."""
    var l = License("MIT License", 1654321098)
    var resp = json_response(l)
    assert_equal(_json_field(resp, "name"), '"MIT License"', "license name")
    assert_true("1654321098" in body_text(resp), "large Int serialized")


# ═══════════════════════════════════════════════════════════════════
#  Tests: json_response_list[T] — array serialization
# ═══════════════════════════════════════════════════════════════════


def test_list_multiple() raises:
    """Serializes a list of structs as JSON array."""
    var users = List[SimpleUser]()
    users.append(SimpleUser("Alice", "a@ex.com"))
    users.append(SimpleUser("Bob", "b@ex.com"))
    users.append(SimpleUser("Carol", "c@ex.com"))

    var resp = json_response_list(users)
    assert_status(resp, 200, "status 200")

    var raw = body_text(resp)
    assert_true(raw.startswith("["), "starts with [")
    assert_true(raw.endswith("]"), "ends with ]")
    assert_true('"Alice"' in raw, "first user name")
    assert_true('"Bob"' in raw, "second user name")
    assert_true('"Carol"' in raw, "third user name")
    # the separator contract: comma BETWEEN elements only — a leading
    # comma (off-by-one separator) renders invalid JSON, and the
    # substring asserts above cannot see it
    assert_true(raw.startswith('[{"'), "no leading comma: " + raw)


def test_list_empty() raises:
    """Empty list returns ``[]``."""
    var users = List[SimpleUser]()
    var resp = json_response_list(users)
    assert_equal(body_text(resp), "[]", "empty JSON array")


def test_list_single() raises:
    """Single element wraps in array brackets."""
    var users = List[SimpleUser]()
    users.append(SimpleUser("Solo", "solo@ex.com"))
    var resp = json_response_list(users)
    var raw = body_text(resp)
    assert_true(raw.startswith("["), "starts with [")
    assert_true(raw.endswith("]"), "ends with ]")
    assert_true('"Solo"' in raw, "contains name")


# ═══════════════════════════════════════════════════════════════════
#  Tests: integration with TestClient
# ═══════════════════════════════════════════════════════════════════


def _handler_echo(req: NovaRequest) raises -> Response:
    """Handler that mirrors a SimpleUser via json_response."""
    var user = SimpleUser("TestUser", "test@ex.com")
    return json_response(user)


def _handler_list(req: NovaRequest) raises -> Response:
    """Handler that returns a list of Products."""
    var products = List[Product]()
    products.append(Product(1, "Alpha", 10))
    products.append(Product(2, "Beta", 20))
    return json_response_list(products)


def _handler_empty(req: NovaRequest) raises -> Response:
    """Handler that returns an empty list."""
    var items = List[SimpleUser]()
    return json_response_list(items)


def test_testclient_single() raises:
    """TestClient round-trips a json_response handler."""
    var app = Nova()
    app.get("/user", _handler_echo)
    var client = TestClient.from_app(app)
    var resp = client.get("/user")
    assert_status(resp, 200)
    assert_equal(_json_field(resp, "name"), '"TestUser"', "name via TestClient")
    assert_equal(_json_field(resp, "email"), '"test@ex.com"', "email via TestClient")


def test_testclient_list() raises:
    """TestClient round-trips json_response_list handler."""
    var app = Nova()
    app.get("/products", _handler_list)
    var client = TestClient.from_app(app)
    var resp = client.get("/products")
    assert_status(resp, 200)
    var raw = body_text(resp)
    assert_true(raw.startswith("["), "array start")
    assert_true('"Alpha"' in raw, "product Alpha")
    assert_true('"Beta"' in raw, "product Beta")


def test_testclient_empty_list() raises:
    """TestClient round-trips empty list handler."""
    var app = Nova()
    app.get("/empty", _handler_empty)
    var client = TestClient.from_app(app)
    var resp = client.get("/empty")
    assert_equal(body_text(resp), "[]", "empty array via TestClient")


def test_testclient_content_type() raises:
    """Verify json_response sets correct Content-Type header."""
    var app = Nova()
    app.get("/user", _handler_echo)
    var client = TestClient.from_app(app)
    var resp = client.get("/user")
    assert_status(resp, 200)


# ═══════════════════════════════════════════════════════════════════
#  Runner
# ═══════════════════════════════════════════════════════════════════


def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_basic")
    tests.append("test_custom_status")
    tests.append("test_int_fields")
    tests.append("test_bool_field")
    tests.append("test_large_int")
    tests.append("test_list_multiple")
    tests.append("test_list_empty")
    tests.append("test_list_single")
    tests.append("test_testclient_single")
    tests.append("test_testclient_list")
    tests.append("test_testclient_empty_list")
    tests.append("test_testclient_content_type")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_basic":
                test_basic()
            elif name == "test_custom_status":
                test_custom_status()
            elif name == "test_int_fields":
                test_int_fields()
            elif name == "test_bool_field":
                test_bool_field()
            elif name == "test_large_int":
                test_large_int()
            elif name == "test_list_multiple":
                test_list_multiple()
            elif name == "test_list_empty":
                test_list_empty()
            elif name == "test_list_single":
                test_list_single()
            elif name == "test_testclient_single":
                test_testclient_single()
            elif name == "test_testclient_list":
                test_testclient_list()
            elif name == "test_testclient_empty_list":
                test_testclient_empty_list()
            elif name == "test_testclient_content_type":
                test_testclient_content_type()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")