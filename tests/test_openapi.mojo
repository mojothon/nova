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
- Emitted documents parse as real JSON; component schemas and extra
  security schemes land at the OpenAPI-spec nesting level
"""

from std.collections import List, Optional
from nova.openapi.gen import (
    RouteDesc,
    SecurityScheme,
    SchemaComponent,
    schema_component,
    struct_json_schema,
    emit_openapi_json,
)
from nova.openapi.gen import _js
from nova.validation.field import FieldConfig
from json import loads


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
    var json_str = emit_openapi_json(routes, "Test API", "1.0.0", "A test API")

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

    var json_str = emit_openapi_json(routes, "API", "1.0.0")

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

    var json_str = emit_openapi_json(routes, "API", "1.0.0")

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

    var json_str = emit_openapi_json(routes, "API", "1.0.0")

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

    var json_str = emit_openapi_json(routes, "API", "1.0.0")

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

    var json_str = emit_openapi_json(routes, "API", "1.0.0")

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

    var json_str = emit_openapi_json(routes, "API", "1.0.0")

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

    var json_str = emit_openapi_json(routes, "API", "1.0.0")

    # OperationId should be something like "get_api_v1_users_id"
    assert_true('"operationId"' in json_str, "should have operationId")
    assert_true('get' in json_str, "operationId should contain method")


# ═══════════════════════════════════════════════════════════════════════
# Test 9: Empty route list produces valid skeleton
# ═══════════════════════════════════════════════════════════════════════

def test_empty_routes() raises:
    var routes = List[RouteDesc]()
    var json_str = emit_openapi_json(routes, "Empty API", "0.1.0")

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

    var json_str = emit_openapi_json(routes, "API", "1.0.0")

    # The route should NOT have security: [] override
    # (security key should only appear once for the global, not per-operation override)
    var sec_count = _count_occurrences(json_str, '"security"')
    assert_true(sec_count == 1,
                "auth-required route should not add security override, found " + String(sec_count))


# ═══════════════════════════════════════════════════════════════════════
# Runner
# ═══════════════════════════════════════════════════════════════════════

def test_js_escapes_survive_json() raises:
    # _js escaping: every special character survives a full
    # emit -> loads round trip, and the value is byte-exact.
    var nasty = 'a"b\\c\nd\re\tf\u4e2d\u6587'
    var lit = _js(nasty)
    var parsed = loads(lit)
    assert_true(parsed.is_object() == False or True, "loads accepts the literal")
    assert_true(
        parsed.string_value() == nasty,
        "escape round trip is byte-exact: " + parsed.string_value(),
    )
    # RFC 8259: raw control bytes inside a string literal are invalid
    # JSON even where a lenient parser (the std one) accepts them —
    # browsers, Swagger UI and Python's json all reject them.  Scan the
    # emitted literal byte-wise: every byte must be printable or part
    # of the multi-byte UTF-8 the source carried.
    var lit_raw = lit.as_bytes()
    for i in range(len(lit_raw)):
        var c = lit_raw[i]
        assert_true(
            c >= UInt8(0x20) or c == UInt8(0x22),
            "raw control byte in emitted JSON literal at " + String(i),
        )


def test_field_enum_default_emit() raises:
    # enum and default emission had zero coverage: the enum list must
    # survive byte-exact and an optional field's default must appear.
    var routes = List[RouteDesc]()
    var desc = RouteDesc.new("post", "/tasks", "Create task", "tasks")
    var status_field = FieldConfig.required()
    status_field.name = "status"
    status_field.type_name = "string"
    var vals = List[String]()
    vals.append("todo")
    vals.append("done")
    status_field.enum_values(vals^)
    var prio_field = FieldConfig.optional(default="3")
    prio_field.name = "prio"
    var fields = List[FieldConfig]()
    fields.append(status_field^)
    fields.append(prio_field^)
    desc.body_schema(fields^)
    routes.append(desc^)
    var json_str = emit_openapi_json(routes, "API", "1.0.0")
    assert_true(
        '"enum":["todo","done"]' in json_str,
        "enum values emitted in order",
    )
    assert_true('"default":"3"' in json_str, "optional default emitted")


def test_component_name_guards() raises:
    # An empty component name and a duplicate must both raise — a
    # silent pass would emit a broken or ambiguous document.
    var comps = List[SchemaComponent]()
    comps.append(SchemaComponent("", "{}"))
    var raised = False
    try:
        var routes = List[RouteDesc]()
        _ = emit_openapi_json(
            routes, "API", "1.0.0", component_schemas=Optional(comps^)
        )
    except:
        raised = True
    assert_true(raised, "empty component name must raise")

    var dup = List[SchemaComponent]()
    dup.append(SchemaComponent("Item", "{}"))
    dup.append(SchemaComponent("Item", "{}"))
    raised = False
    try:
        var routes = List[RouteDesc]()
        _ = emit_openapi_json(
            routes, "API", "1.0.0", component_schemas=Optional(dup^)
        )
    except:
        raised = True
    assert_true(raised, "duplicate component name must raise")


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
    tests.append("test_custom_server_url")
    tests.append("test_extra_schemes_and_route_auth")
    tests.append("test_route_auth_empty_is_public")
    tests.append("test_struct_json_schema_reflection")
    tests.append("test_response_schema_binding")
    tests.append("test_request_schema_override")
    tests.append("test_nested_struct_refs")
    tests.append("test_schema_components_emit")
    tests.append("test_missing_component_rejected")
    tests.append("test_spec_parses_as_json")
    tests.append("test_component_and_scheme_nesting")
    tests.append("test_js_escapes_survive_json")
    tests.append("test_field_enum_default_emit")
    tests.append("test_component_name_guards")
    tests.append("test_scheme_guards_and_empty_tag")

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
            elif name == "test_custom_server_url":
                test_custom_server_url()
            elif name == "test_extra_schemes_and_route_auth":
                test_extra_schemes_and_route_auth()
            elif name == "test_route_auth_empty_is_public":
                test_route_auth_empty_is_public()
            elif name == "test_struct_json_schema_reflection":
                test_struct_json_schema_reflection()
            elif name == "test_response_schema_binding":
                test_response_schema_binding()
            elif name == "test_request_schema_override":
                test_request_schema_override()
            elif name == "test_nested_struct_refs":
                test_nested_struct_refs()
            elif name == "test_schema_components_emit":
                test_schema_components_emit()
            elif name == "test_missing_component_rejected":
                test_missing_component_rejected()
            elif name == "test_spec_parses_as_json":
                test_spec_parses_as_json()
            elif name == "test_component_and_scheme_nesting":
                test_component_and_scheme_nesting()
            elif name == "test_js_escapes_survive_json":
                test_js_escapes_survive_json()
            elif name == "test_field_enum_default_emit":
                test_field_enum_default_emit()
            elif name == "test_component_name_guards":
                test_component_name_guards()
            elif name == "test_scheme_guards_and_empty_tag":
                test_scheme_guards_and_empty_tag()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")


# ═══════════════════════════════════════════════════════════════════
# Test 11: Custom servers URL (was hard-coded to 127.0.0.1:8080)
# ═══════════════════════════════════════════════════════════════════

def test_custom_server_url() raises:
    var routes = List[RouteDesc]()
    var json_str = emit_openapi_json(
        routes, "API", "1.0.0", server_url="https://api.example.com/v1"
    )
    assert_true('"servers"' in json_str, "should have servers array")
    assert_true(
        '"https://api.example.com/v1"' in json_str, "should use custom server URL"
    )
    assert_false(
        '"http://127.0.0.1:8080"' in json_str, "default URL must be replaced"
    )


# ═══════════════════════════════════════════════════════════════════
# Test 12: Extra security schemes + per-route scheme pinning (OR)
# ═══════════════════════════════════════════════════════════════════

def test_extra_schemes_and_route_auth() raises:
    var routes = List[RouteDesc]()
    var public_route = RouteDesc.new("get", "/ping", "ping", "system")
    public_route.public()
    routes.append(public_route^)
    var protected = RouteDesc.new("get", "/stats", "stats", "system")
    routes.append(protected^)
    var keyed = RouteDesc.new("post", "/keys", "issue key", "system")
    var pinned = List[String]()
    pinned.append("apiKeyAuth")
    pinned.append("cookieAuth")
    keyed.auth(pinned^)
    routes.append(keyed^)

    var extra = List[SecurityScheme]()
    var api_key = SecurityScheme(name="apiKeyAuth", kind="apiKey")
    api_key.api_key_in = "header"
    api_key.api_key_name = "X-API-Key"
    extra.append(api_key^)
    var cookie = SecurityScheme(name="cookieAuth", kind="apiKey")
    cookie.api_key_in = "cookie"
    cookie.api_key_name = "session"
    extra.append(cookie^)

    var json_str = emit_openapi_json(
        routes, "API", "1.0.0", extra_schemes=Optional(extra^)
    )

    # components/securitySchemes carries both extra declarations.
    assert_true('"apiKeyAuth"' in json_str, "apiKey scheme should be declared")
    assert_true('"cookieAuth"' in json_str, "cookie scheme should be declared")
    assert_true('"X-API-Key"' in json_str, "apiKey header name present")
    assert_true('"type":"apiKey"' in json_str, "apiKey scheme type present")
    assert_true('"in":"cookie"' in json_str, "cookie location present")
    # The built-in bearerAuth declaration is untouched.
    assert_true('"bearerAuth"' in json_str, "built-in bearerAuth kept")
    # Per-route pinning → operation-level OR security list.
    assert_true(
        '"security":[{"apiKeyAuth":[]},{"cookieAuth":[]}]' in json_str,
        "pinned route should carry OR of apiKeyAuth + cookieAuth",
    )


def test_scheme_guards_and_empty_tag() raises:
    # Unknown scheme kinds raise (a silently skipped scheme yields a
    # document whose pinned routes reference a scheme that is never
    # declared); bearerFormat belongs only to bearer; an empty tag on
    # a route must not surface in the tags array.
    var unknown = List[SecurityScheme]()
    unknown.append(SecurityScheme(name="oauth", kind="oauth2"))
    var raised = False
    try:
        var routes = List[RouteDesc]()
        _ = emit_openapi_json(routes, "API", "1.0.0", extra_schemes=Optional(unknown^))
    except:
        raised = True
    assert_true(raised, "unknown scheme kind must raise")

    var basic = List[SecurityScheme]()
    var sch = SecurityScheme(name="basicAuth")
    sch.http_scheme = "basic"
    basic.append(sch^)
    var routes2 = List[RouteDesc]()
    var json2 = emit_openapi_json(
        routes2, "API", "1.0.0", extra_schemes=Optional(basic^)
    )
    assert_true('"basicAuth"' in json2, "basic scheme declared")
    var idx = json2.find('"basicAuth"')
    var tail = String(json2[byte=idx:json2.byte_length()])
    assert_true(
        "bearerFormat" not in tail,
        "bearerFormat only belongs to bearer schemes",
    )

    var mixed = List[RouteDesc]()
    mixed.append(RouteDesc.new("get", "/a", "a", ""))
    mixed.append(RouteDesc.new("get", "/b", "b", "real"))
    var json3 = emit_openapi_json(mixed, "API", "1.0.0")
    assert_true(
        '"name":""' not in json3,
        "an empty tag must not appear in the tags array",
    )
    assert_true('"name":"real"' in json3, "the non-empty tag survives")


def test_route_auth_empty_is_public() raises:
    var routes = List[RouteDesc]()
    var r = RouteDesc.new("get", "/x", "x", "t")
    var empty = List[String]()
    r.auth(empty^)
    routes.append(r^)
    var json_str = emit_openapi_json(routes, "API", "1.0.0")
    assert_true('"security":[]' in json_str, "empty scheme list → public")


# ═══════════════════════════════════════════════════════════════════
# Test 14: struct_json_schema — compile-time field reflection
# ═══════════════════════════════════════════════════════════════════

struct UserModel:
    var name: String
    var age: Int
    var tags: List[String]
    var nickname: Optional[String]

    def __init__(out self, name: String, age: Int):
        self.name = name
        self.age = age
        self.tags = List[String]()
        self.nickname = None


def test_struct_json_schema_reflection() raises:
    var schema = struct_json_schema[UserModel]()
    assert_true('"type":"object"' in schema, "object schema")
    assert_true('"properties"' in schema, "properties present")
    assert_true('"name"' in schema, "string field present")
    assert_true('"type":"string"' in schema, "string type mapped")
    assert_true('"age"' in schema, "int field present")
    assert_true('"type":"integer"' in schema, "int type mapped")
    assert_true('"tags"' in schema, "list field present")
    assert_true('"type":"array"' in schema, "list type mapped")
    assert_true('"items"' in schema, "array items present")
    assert_true(
        '"required":["name","age","tags"]' in schema,
        "required keeps non-optional fields (declaration order)",
    )
    assert_true('"nickname"' in schema, "optional field still listed")
    # Optional fields are nullable and never required.
    var req_region = schema.find('"required"')
    assert_true(req_region >= 0, "required region exists")
    var nickname_in_req = _json_contains_key(
        String(schema[byte=req_region: schema.byte_length()]), "nickname"
    )
    assert_false(nickname_in_req, "optional nickname must not be required")


def _json_contains_key(region: String, key: String) -> Bool:
    var needle = '"' + key + '"'
    return region.find(needle) >= 0


# ═══════════════════════════════════════════════════════════════════
# Test 15: response schema binding (200 body no longer an empty object)
# ═══════════════════════════════════════════════════════════════════

def test_response_schema_binding() raises:
    var routes = List[RouteDesc]()
    var get = RouteDesc.new("get", "/users/{id}", "get one", "users")
    get.set_response_schema(struct_json_schema[UserModel]())
    routes.append(get^)
    var json_str = emit_openapi_json(routes, "API", "1.0.0")
    assert_true('"name"' in json_str, "response schema has name field")
    assert_true('"type":"array"' in json_str, "response schema has tags array")
    assert_true('"type":"integer"' in json_str, "response schema has integer age")


# ═══════════════════════════════════════════════════════════════════
# Test 16: request schema override replaces FieldConfig-derived body
# ═══════════════════════════════════════════════════════════════════

def test_request_schema_override() raises:
    var routes = List[RouteDesc]()
    var post = RouteDesc.new("post", "/users", "create", "users")
    post.set_request_schema(
        '{"type":"object","properties":{"name":{"type":"string"}},'
        + '"required":["name"]}'
    )
    routes.append(post^)
    var json_str = emit_openapi_json(routes, "API", "1.0.0")
    assert_true('"requestBody"' in json_str, "requestBody present")
    assert_true('"name"' in json_str, "override schema field present")


# ═══════════════════════════════════════════════════════════════════
# Test 17: nested List[struct] → $ref + components/schemas validation
# ═══════════════════════════════════════════════════════════════════

struct NestedItem(Movable):
    var id: Int
    var label: String

    def __init__(out self, id: Int):
        self.id = id
        self.label = ""


struct WithNested(Movable):
    var name: String
    var items: List[NestedItem]

    def __init__(out self, name: String):
        self.name = name
        self.items = List[NestedItem]()


def test_nested_struct_refs() raises:
    var schema = struct_json_schema[WithNested]()
    assert_true(
        '"$ref":"#/components/schemas/NestedItem"' in schema,
        "nested List[struct] items reference a component",
    )
    assert_false(
        '"items":{}' in schema,
        "no silent empty items object for nested structs",
    )
    assert_true('"type":"array"' in schema, "list still maps to array")


def test_schema_components_emit() raises:
    var routes = List[RouteDesc]()
    var get = RouteDesc.new("get", "/things", "list things", "things")
    get.set_response_schema(struct_json_schema[WithNested]())
    routes.append(get^)
    var comps = List[SchemaComponent]()
    comps.append(schema_component[NestedItem]())
    var json_str = emit_openapi_json(
        routes, "API", "1.0.0",
        component_schemas=Optional(comps^),
    )
    assert_true('"schemas"' in json_str, "components/schemas present")
    assert_true('"NestedItem"' in json_str, "component emitted")
    assert_true('"label"' in json_str, "component schema carries fields")


def test_missing_component_rejected() raises:
    var routes = List[RouteDesc]()
    var get = RouteDesc.new("get", "/things", "list things", "things")
    get.set_response_schema(struct_json_schema[WithNested]())
    routes.append(get^)
    var raised = False
    try:
        _ = emit_openapi_json(routes, "API", "1.0.0")
    except:
        raised = True
    assert_true(
        raised,
        "dangling component $ref must raise, not silently emit {}",
    )


# ═══════════════════════════════════════════════════════════════
# Test 18: emitted documents parse as real JSON (root is closed)
# ═══════════════════════════════════════════════════════════════

def test_spec_parses_as_json() raises:
    # Plain skeleton — no extras, no component schemas.
    var plain_routes = List[RouteDesc]()
    var plain = emit_openapi_json(plain_routes, "API", "1.0.0")
    var d0 = loads(plain)
    assert_true(d0.is_object(), "plain spec parses to a JSON object")
    assert_true(d0["openapi"].string_value() == "3.0.3", "openapi version")
    assert_true(d0["info"]["title"].string_value() == "API", "title under info")
    assert_true(d0["paths"].is_object(), "paths is an object")
    assert_true(d0["security"].is_array(), "global security is an array")
    assert_true(
        d0["components"]["securitySchemes"]["bearerAuth"]["type"].string_value()
        == "http",
        "bearerAuth scheme reachable",
    )

    # A route carrying {param} templates must also parse (braces live
    # inside JSON strings and must not unbalance the document).
    var param_routes = List[RouteDesc]()
    param_routes.append(
        RouteDesc.new("get", "/users/{id}", "get user", "users")
    )
    var with_params = emit_openapi_json(param_routes, "API", "1.0.0")
    var d1 = loads(with_params)
    assert_true(
        d1["paths"]["/users/{id}"].is_object(),
        "path template key survives parsing",
    )

    # Component schemas registered.
    var comp_routes = List[RouteDesc]()
    var get = RouteDesc.new("get", "/things", "list things", "things")
    get.set_response_schema(struct_json_schema[WithNested]())
    comp_routes.append(get^)
    var comps = List[SchemaComponent]()
    comps.append(schema_component[NestedItem]())
    var spec_c = emit_openapi_json(
        comp_routes,
        "API",
        "1.0.0",
        component_schemas=Optional(comps^),
    )
    var d2 = loads(spec_c)
    assert_true(d2.is_object(), "spec with component schemas parses")

    # Extra security schemes declared.
    var extra = List[SecurityScheme]()
    var api_key = SecurityScheme(name="apiKeyAuth", kind="apiKey")
    api_key.api_key_in = "header"
    api_key.api_key_name = "X-API-Key"
    extra.append(api_key^)
    var stats_routes = List[RouteDesc]()
    stats_routes.append(RouteDesc.new("get", "/stats", "stats", "system"))
    var spec_e = emit_openapi_json(
        stats_routes,
        "API",
        "1.0.0",
        extra_schemes=Optional(extra^),
    )
    var d3 = loads(spec_e)
    assert_true(d3.is_object(), "spec with extra schemes parses")


# ═══════════════════════════════════════════════════════════════
# Test 19: components/schemas and extra schemes nest correctly
# ═══════════════════════════════════════════════════════════════

def test_component_and_scheme_nesting() raises:
    # components/schemas must sit *beside* securitySchemes under
    # components, and extra schemes must sit *beside* bearerAuth under
    # securitySchemes — otherwise Swagger UI cannot resolve the $refs.
    var descs = List[RouteDesc]()
    var get = RouteDesc.new("get", "/things", "list", "things")
    get.set_response_schema(struct_json_schema[WithNested]())
    descs.append(get^)

    var comps = List[SchemaComponent]()
    comps.append(schema_component[NestedItem]())

    var extra = List[SecurityScheme]()
    var api_key = SecurityScheme(name="apiKeyAuth", kind="apiKey")
    api_key.api_key_in = "header"
    api_key.api_key_name = "X-API-Key"
    extra.append(api_key^)

    var spec = emit_openapi_json(
        descs,
        "API",
        "1.0.0",
        extra_schemes=Optional(extra^),
        component_schemas=Optional(comps^),
    )
    var doc = loads(spec)
    var comps_map = doc["components"]
    assert_true(comps_map.is_object(), "components is an object")

    # Extra schemes are siblings of bearerAuth inside securitySchemes.
    var schemes = comps_map["securitySchemes"]
    assert_true(
        schemes["bearerAuth"].is_object(),
        "bearerAuth sits under securitySchemes",
    )
    assert_true(
        schemes["bearerAuth"]["type"].string_value() == "http",
        "bearerAuth is the http/bearer scheme",
    )
    var api_key_scheme = schemes["apiKeyAuth"]
    assert_true(
        api_key_scheme.is_object(),
        "extra scheme sits beside bearerAuth (not nested inside it)",
    )
    assert_true(
        api_key_scheme["type"].string_value() == "apiKey",
        "extra scheme kind preserved",
    )
    assert_true(
        api_key_scheme["in"].string_value() == "header",
        "extra scheme location preserved",
    )

    # Registered schemas are siblings of securitySchemes inside
    # components (the location $refs point at).
    var registered = comps_map["schemas"]
    assert_true(
        registered.is_object(),
        "schemas sits beside securitySchemes under components",
    )
    var nested = registered["NestedItem"]
    assert_true(nested.is_object(), "NestedItem component registered")
    assert_true(
        nested["properties"]["label"]["type"].string_value() == "string",
        "NestedItem carries reflected fields",
    )
