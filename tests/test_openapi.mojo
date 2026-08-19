"""Unit tests for Nova OpenAPI 3.0 JSON generation.

Validates:
- Basic JSON structure (openapi version, info, servers, security)
- Single route → proper path entry
- Route tags extraction and deduplication
- Path parameter generation from {param} placeholders
- Public route (requires_auth=False) → security: []
- Request body schema generation from FieldConfig
- Multiple routes grouped by path template
- Operation ID generation pattern
- Empty route list produces valid skeleton
"""

from std.collections import List
from nova.openapi.gen import RouteDesc, emit_openapi_json
from nova.validation.field import FieldConfig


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
# Test 1: Basic structure — openapi version, info, servers are present
# ═══════════════════════════════════════════════════════════════════════

def test_basic_structure() raises:
    var routes = List[RouteDesc]()
    var json_str = emit_openapi_json(routes^, "Test API", "1.0.0", "A test API")

    assert_true('"openapi"' in json_str, "should have openapi version field")
    assert_true('"3.0.3"' in json_str, "should be OpenAPI 3.0.3")
    assert_true('"Test API"' in json_str, "should have API title")
    assert_true('"1.0.0"' in json_str, "should have API version")
    assert_true('"A test API"' in json_str, "should have API description")
    assert_true('"servers"' in json_str, "should have servers array")
    assert_true('"http://127.0.0.1:8080"' in json_str, "should have default server URL")
    assert_true('"paths"' in json_str, "should have paths object")
    assert_true('"bearerAuth"' in json_str, "should have bearerAuth security scheme")
    assert_true('"JWT"' in json_str, "should have JWT bearer format")


# ═══════════════════════════════════════════════════════════════════════
# Test 2: Single route generates proper path entry
# ═══════════════════════════════════════════════════════════════════════

def test_single_route() raises:
    var routes = List[RouteDesc]()
    var desc = RouteDesc.new("get", "/users", "List all users", "users")
    routes.append(desc^)

    var json_str = emit_openapi_json(routes^, "API", "1.0.0")

    assert_true('"/users"' in json_str, "should contain /users path")
    assert_true('"get"' in json_str, "should have get method")
    assert_true('"List all users"' in json_str, "should have summary")
    assert_true('"users"' in json_str, "should have users tag")


# ═══════════════════════════════════════════════════════════════════════
# Test 3: Tags are extracted and deduplicated
# ═══════════════════════════════════════════════════════════════════════

def test_route_tags() raises:
    var routes = List[RouteDesc]()
    routes.append(RouteDesc.new("get", "/items", "List items", "items"))
    routes.append(RouteDesc.new("post", "/items", "Create item", "items"))
    routes.append(RouteDesc.new("get", "/users", "List users", "users"))

    var json_str = emit_openapi_json(routes^, "API", "1.0.0")

    # tags array should appear and have items and users (deduplicated)
    assert_true('"tags"' in json_str, "should have tags array")
    # Count occurrences of items tag
    var items_count = _count_occurrences(json_str, '"name":"items"')
    assert_true(items_count == 1, "items tag should appear exactly once, got " + String(items_count))
    
    var users_count = _count_occurrences(json_str, '"name":"users"')
    assert_true(users_count == 1, "users tag should appear exactly once, got " + String(users_count))


def _count_occurrences(s: String, pattern: String) -> Int:
    var count = 0
    var pos = 0
    while pos <= s.byte_length() - pattern.byte_length():
        var is_match = True
        for i in range(pattern.byte_length()):
            if Int(s.unsafe_ptr().unsafe_offset(pos + i)[]) != Int(pattern.unsafe_ptr().unsafe_offset(i)[]):
                is_match = False
                break
        if is_match:
            count += 1
        pos += 1
    return count


# ═══════════════════════════════════════════════════════════════════════
# Test 4: Path parameters are generated from {param} placeholders
# ═══════════════════════════════════════════════════════════════════════

def test_path_params() raises:
    var routes = List[RouteDesc]()
    routes.append(RouteDesc.new("get", "/users/{id}", "Get user", "users"))

    var json_str = emit_openapi_json(routes^, "API", "1.0.0")

    assert_true('"parameters"' in json_str, "should have parameters for path params")
    assert_true('"id"' in json_str, "should have id parameter name")
    assert_true('"path"' in json_str, "parameter should be in=path")
    assert_true('"required"' in json_str, "path parameter should be required")
    assert_true('"string"' in json_str, "path parameter schema type should be string")


# ═══════════════════════════════════════════════════════════════════════
# Test 5: Public route has empty security array
# ═══════════════════════════════════════════════════════════════════════

def test_public_route() raises:
    var routes = List[RouteDesc]()
    var desc = RouteDesc.new("post", "/auth/register", "Register", "auth")
    desc.public()
    routes.append(desc^)

    var json_str = emit_openapi_json(routes^, "API", "1.0.0")

    # Public route should override security to empty array
    assert_true('"security":[]' in json_str, "public route should have security: []")
    # Global security should still exist
    assert_true('"security":[{"bearerAuth":[]}]' in json_str,
                "global security should have bearerAuth")


# ═══════════════════════════════════════════════════════════════════════
# Test 6: Request body schema from FieldConfig
# ═══════════════════════════════════════════════════════════════════════

def test_request_body_schema() raises:
    var routes = List[RouteDesc]()
    var desc = RouteDesc.new("post", "/users", "Create user", "users")

    var name_field = FieldConfig.required()
    name_field.name = "name"
    name_field.type_name = "string"
    name_field.min_length(1)
    name_field.max_length(128)

    var email_field = FieldConfig.required()
    email_field.name = "email"
    email_field.type_name = "string"

    var fields = List[FieldConfig]()
    fields.append(name_field^)
    fields.append(email_field^)
    desc.body_schema(fields^)
    routes.append(desc^)

    var json_str = emit_openapi_json(routes^, "API", "1.0.0")

    assert_true('"requestBody"' in json_str, "should have requestBody")
    assert_true('"application/json"' in json_str, "should have application/json content type")
    assert_true('"schema"' in json_str, "should have schema")
    assert_true('"properties"' in json_str, "should have properties")
    assert_true('"name"' in json_str, "should have name property")
    assert_true('"email"' in json_str, "should have email property")
    assert_true('"required"' in json_str, "should have required array")
    assert_true('"minLength"' in json_str, "should have minLength for name field")
    assert_true('"maxLength"' in json_str, "should have maxLength for name field")


# ═══════════════════════════════════════════════════════════════════════
# Test 7: Multiple routes grouped by path template
# ═══════════════════════════════════════════════════════════════════════

def test_multiple_routes() raises:
    var routes = List[RouteDesc]()
    routes.append(RouteDesc.new("get", "/users", "List users", "users"))
    routes.append(RouteDesc.new("post", "/users", "Create user", "users"))
    routes.append(RouteDesc.new("get", "/health", "Health check", "system"))

    var json_str = emit_openapi_json(routes^, "API", "1.0.0")

    # Both methods should be under /users path
    assert_true('"/users"' in json_str, "should have /users")
    assert_true('"get"' in json_str, "should have get method")
    assert_true('"post"' in json_str, "should have post method")
    assert_true('"/health"' in json_str, "should have /health")


# ═══════════════════════════════════════════════════════════════════════
# Test 8: Operation ID follows method_path pattern
# ═══════════════════════════════════════════════════════════════════════

def test_operation_id() raises:
    var routes = List[RouteDesc]()
    routes.append(RouteDesc.new("get", "/api/v1/users/{id}", "Get user", "users"))

    var json_str = emit_openapi_json(routes^, "API", "1.0.0")

    # OperationId should be something like "get_api_v1_users_id"
    assert_true('"operationId"' in json_str, "should have operationId")
    assert_true('get' in json_str, "operationId should contain method")


# ═══════════════════════════════════════════════════════════════════════
# Test 9: Empty route list produces valid skeleton
# ═══════════════════════════════════════════════════════════════════════

def test_empty_routes() raises:
    var routes = List[RouteDesc]()
    var json_str = emit_openapi_json(routes^, "Empty API", "0.1.0")

    # Should have valid JSON structure even with no routes
    assert_true('"openapi"' in json_str, "should have openapi field")
    assert_true('"info"' in json_str, "should have info field")
    assert_true('"Empty API"' in json_str, "should have title")
    assert_true('"paths"' in json_str, "should have paths field")
    assert_true('"components"' in json_str, "should have components field")


# ═══════════════════════════════════════════════════════════════════════
# Test 10: Required auth (default) includes bearerAuth security
# ═══════════════════════════════════════════════════════════════════════

def test_required_auth_default() raises:
    var routes = List[RouteDesc]()
    # RouteDesc defaults to requires_auth=True
    routes.append(RouteDesc.new("get", "/private", "Private endpoint", "private"))

    var json_str = emit_openapi_json(routes^, "API", "1.0.0")

    # The route should NOT have security: [] override
    # (security key should only appear once for the global, not per-operation override)
    var sec_count = _count_occurrences(json_str, '"security"')
    assert_true(sec_count == 1,
                "auth-required route should not add security override, found " + String(sec_count))


# ═══════════════════════════════════════════════════════════════════════
# Runner
# ═══════════════════════════════════════════════════════════════════════

def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_basic_structure")
    tests.append("test_single_route")
    tests.append("test_route_tags")
    tests.append("test_path_params")
    tests.append("test_public_route")
    tests.append("test_request_body_schema")
    tests.append("test_multiple_routes")
    tests.append("test_operation_id")
    tests.append("test_empty_routes")
    tests.append("test_required_auth_default")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_basic_structure":
                test_basic_structure()
            elif name == "test_single_route":
                test_single_route()
            elif name == "test_route_tags":
                test_route_tags()
            elif name == "test_path_params":
                test_path_params()
            elif name == "test_public_route":
                test_public_route()
            elif name == "test_request_body_schema":
                test_request_body_schema()
            elif name == "test_multiple_routes":
                test_multiple_routes()
            elif name == "test_operation_id":
                test_operation_id()
            elif name == "test_empty_routes":
                test_empty_routes()
            elif name == "test_required_auth_default":
                test_required_auth_default()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
