"""Tests for OpenAPI auto-derivation from Router.

Validates:
- auto_route_descs() derives RouteDesc from Router trie
- emit_openapi_from_router() produces valid OpenAPI JSON
- Path tag extraction
"""

from std.collections import List
from std.python import Python

from nova.http import Response, HeaderMap

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.validation.field import FieldConfig
from nova.validation import Schema
from std.testing import assert_true
from nova.openapi.gen import (
    SchemaComponent,
    SecurityScheme,
    _append_unique_refs,
    _ref_targets,
    _extract_path_params,
    _short_name,
    _json_type_of,
    _sub_index,
    struct_json_schema,
    _char_index,
)
from nova.openapi import (
    RouteDesc, auto_route_descs, emit_openapi_json,
    emit_openapi_from_router,
)
from nova.routing.router import Router
from nova.http.responses import json as json_resp, text
from nova.testing.client import TestClient, body_text
from nova.testing.check import check


# ── Handlers ───────────────────────────────────────────────────────


def _list_users(req: NovaRequest) raises -> Response:
    return json_resp('{"users":[]}')


def _get_user(req: NovaRequest) raises -> Response:
    return json_resp('{"user":{"id":1}}')


def _create_user(req: NovaRequest) raises -> Response:
    return json_resp('{"id":1}', 201)


def _get_user_posts(req: NovaRequest) raises -> Response:
    return json_resp('{"posts":[]}')


# ── Tests ──────────────────────────────────────────────────────────


def _test_auto_route_descs() raises:
    """auto_route_descs discovers routes from Router trie."""
    var app = Nova()
    app.get("/users", _list_users)
    app.get("/users/{id}", _get_user)
    app.post("/users", _create_user)
    app.get("/users/{id}/posts", _get_user_posts)
    var client = TestClient.from_app(app)

    # The router is consumed by from_app, so we use the handler's router
    # Actually, we can't access router after from_app. Use a separate router.
    var router = Router()
    router.add_route("GET", "/users", _list_users)
    router.add_route("GET", "/users/{id}", _get_user)
    router.add_route("POST", "/users", _create_user)
    router.add_route("GET", "/users/{id}/posts", _get_user_posts)

    var descs = auto_route_descs(router)
    # Should have 4 routes
    var expected_count = 4
    check(len(descs) == expected_count, "auto_route_descs expected " + String(expected_count) + " routes, got " + String(len(descs)))
    print("PASS: auto_route_descs route count = " + String(len(descs)))

    # Verify methods are lowercase
    var all_lower = True
    for i in range(len(descs)):
        var m = descs[i].method
        if m != "get" and m != "post":
            all_lower = False
    check(all_lower, "methods should be lowercase")
    print("PASS: auto_route_descs methods are lowercase")


def _test_emit_openapi_from_router() raises:
    """emit_openapi_from_router produces valid OpenAPI JSON."""
    var router = Router()
    router.add_route("GET", "/users", _list_users)
    router.add_route("GET", "/users/{id}", _get_user)
    router.add_route("POST", "/users", _create_user)

    var json_str = emit_openapi_from_router(router, "Test API", "1.0.0")
    # Check key fields
    check('"openapi":"3.0.3"' in json_str, "missing openapi version")
    check('"title":"Test API"' in json_str, "missing title")
    check('"version":"1.0.0"' in json_str, "missing version")
    check('"paths":{' in json_str, "missing paths")
    check('"/users"' in json_str, "missing /users path")
    print("PASS: emit_openapi_from_router has valid structure")


def _test_declared_schema_becomes_request_body() raises:
    """A route's declared validation schema also documents its requestBody.

    Validation and OpenAPI must be同源: one ``schema=`` declaration at
    registration drives both the dispatcher's 422 gate and the generated
    ``requestBody`` schema — the FastAPI experience Nova promises.
    """
    var schema = Schema()
    var name = FieldConfig.required()
    name.min_length(1)
    name.max_length(32)
    schema.field("name", name)

    var router = Router()
    router.add_route("POST", "/users", _create_user, schema=Optional(schema^))

    var json_str = emit_openapi_from_router(router, "Test API", "1.0.0")
    check(
        '"requestBody"' in json_str,
        "declared schema should emit a requestBody in OpenAPI",
    )
    check(
        '"name"' in json_str and '"minLength":1' in json_str,
        "requestBody schema should carry the declared field constraints",
    )
    print("PASS: declared schema -> OpenAPI requestBody (validation/doc 同源)")


def _test_no_schema_route_has_no_request_body() raises:
    """Back-compat: routes without a schema stay schema-less in OpenAPI."""
    var router = Router()
    router.add_route("POST", "/users", _create_user)

    var json_str = emit_openapi_from_router(router, "Test API", "1.0.0")
    check(
        '"requestBody"' not in json_str,
        "no-schema route must not grow a requestBody",
    )
    print("PASS: no-schema route unchanged in OpenAPI")


def _test_path_tag() raises:
    """Tags are derived from first path segment."""
    var router = Router()
    router.add_route("GET", "/users/{id}", _get_user)
    router.add_route("GET", "/api/items", _list_users)

    var descs = auto_route_descs(router)
    var has_users_tag = False
    var has_api_tag = False
    for i in range(len(descs)):
        if descs[i].tag == "Users":
            has_users_tag = True
        if descs[i].tag == "Api":
            has_api_tag = True

    check(has_users_tag, "missing Users tag")
    print("PASS: /users/... tag = Users")
    check(has_api_tag, "missing Api tag")
    print("PASS: /api/items tag = Api")


def _test_emit_json_has_security() raises:
    """emit_openapi_json includes bearerAuth security scheme."""
    var routes = List[RouteDesc]()
    routes.append(RouteDesc(method="get", path="/users"))
    var json_str = emit_openapi_json(routes, "Test", "1.0")
    check('"bearerAuth"' in json_str, "missing bearerAuth")
    check('"securitySchemes"' in json_str, "missing securitySchemes")
    check('"bearerFormat":"JWT"' in json_str, "missing JWT bearer")
    print("PASS: security scheme present")


# ── Main ───────────────────────────────────────────────────────────




def _test_full_field_emission() raises:
    """Every omit-empty emission guard carries real weight.

    Populated fields MUST appear byte-exact; EMPTY constraints must
    NOT appear as \"0\"/\"[]\"/\"\" noise.  The auto flips are
    ``> 0``→``>= 0`` — they differ from the pristine only on the
    empty side, so each guard is killed by an absence assertion.
    """
    var routes = List[RouteDesc]()
    var desc = RouteDesc.new("post", "/tasks", "Create a task", "tasks")

    # enum, required, no length bounds
    var status_field = FieldConfig.required()
    status_field.name = "status"
    status_field.type_name = "string"
    var vals = List[String]()
    vals.append("todo")
    vals.append("done")
    status_field.enum_values(vals^)

    # length bounds, no enum
    var title_field = FieldConfig.required()
    title_field.name = "title"
    title_field.type_name = "string"
    title_field.min_length(2)
    title_field.max_length(40)

    # optional with default, and a plain field with nothing
    var prio_field = FieldConfig.optional(default="3")
    prio_field.name = "prio"
    var plain_field = FieldConfig.required()
    plain_field.name = "note"
    plain_field.type_name = "string"

    # optional with NO default — the >= 0 flip emits an empty one
    var bare_field = FieldConfig.optional()
    bare_field.name = "memo"
    bare_field.type_name = "string"

    var fields = List[FieldConfig]()
    fields.append(status_field^)
    fields.append(title_field^)
    fields.append(prio_field^)
    fields.append(plain_field^)
    fields.append(bare_field^)
    desc.body_schema(fields^)
    routes.append(desc^)

    # a route with NO tag and NO summary — the >= 0 flips emit
    # empty "tags":[""] / "summary":"" noise
    routes.append(RouteDesc.new("get", "/health"))

    var comps = List[SchemaComponent]()
    comps.append(SchemaComponent("Item", '{"type":"object"}'))
    var schemes = List[SecurityScheme]()
    var api_key = SecurityScheme(name="apiKeyAuth", kind="apiKey")
    api_key.description = "Key from header"
    schemes.append(api_key^)
    var bare_scheme = SecurityScheme(name="basicAuth")
    bare_scheme.http_scheme = "basic"
    schemes.append(bare_scheme^)  # description stays empty
    var jwt = SecurityScheme(name="jwtAuth")
    schemes.append(jwt^)  # defaults: kind=http, scheme=bearer, JWT

    var json_str = emit_openapi_json(
        routes,
        "API",
        "1.0.0",
        description="Full doc",
        component_schemas=Optional(comps^),
        extra_schemes=Optional(schemes^),
    )

    # populated constraints are emitted byte-exact
    assert_true(
        json_str.find('"enum":["todo","done"]') >= 0,
        "enum emitted in order",
    )
    assert_true(
        json_str.find('"minLength":2') >= 0,
        "minLength emitted",
    )
    assert_true(
        json_str.find('"maxLength":40') >= 0,
        "maxLength emitted",
    )
    assert_true(
        json_str.find('"default":"3"') >= 0,
        "default emitted",
    )
    assert_true(
        json_str.find('"summary":"Create a task"') >= 0,
        "summary emitted",
    )
    assert_true(
        json_str.find('"description":"Full doc"') >= 0,
        "doc description emitted",
    )
    assert_true(
        json_str.find('"description":"Key from header"') >= 0,
        "scheme description emitted",
    )
    # explicit bearer scheme emits its format field (484 auto-str pin)
    assert_true(
        json_str.find('"jwtAuth":{"type":"http","scheme":"bearer","bearerFormat":"JWT"') >= 0,
        "explicit bearer scheme carries bearerFormat",
    )

    # empty constraints must stay silent — the >= 0 flips emit
    # "0" / [] / "" noise exactly here
    assert_true(
        json_str.find('"enum":[]') < 0,
        "no empty enum array",
    )
    assert_true(
        json_str.find('"minLength":0') < 0,
        "no zero minLength",
    )
    assert_true(
        json_str.find('"maxLength":0') < 0,
        "no zero maxLength",
    )
    assert_true(
        json_str.find('"default":""') < 0,
        "no empty default",
    )
    assert_true(
        json_str.find('"description":""') < 0,
        "no empty description",
    )

    # an empty component list must not open an empty schemas object
    var empty_comps = List[SchemaComponent]()
    var bare = emit_openapi_json(
        routes,
        "Bare",
        "1.0.0",
        component_schemas=Optional(empty_comps^),
    )
    assert_true(
        bare.find('"schemas":{') < 0,
        "no empty schemas object",
    )
    assert_true(
        bare.find('"description":""') < 0,
        "bare spec has no empty description",
    )
    assert_true(
        bare.find('"tags":[""]') < 0,
        "no empty tag array",
    )
    assert_true(
        bare.find('"summary":""') < 0,
        "no empty summary",
    )



def _test_path_tags_and_params() raises:
    """path_tag title-cases the first segment; params are listed.

    Covers the ``path_tag`` byte scanner (leading slash, segment
    scan, empty segment, title-case) and the path-parameters and
    required-array emitters, with JSON-parse and absence checks
    for the ``>= 0`` flip class.
    """
    var router = Router()
    router.add_route("GET", "/users/{id}/posts", _list_users)
    router.add_route("GET", "/", _list_users)
    router.add_route("GET", "/xY", _get_user)
    router.add_route("GET", "/zoo", _list_users)  # lowercase boundary
    router.add_route("GET", "/xZ", _get_user)     # uppercase boundary
    var descs = auto_route_descs(router)

    # tags are title-cased from the first segment
    var has_users = False
    var has_xy = False
    var has_zoo = False
    var has_xz = False
    for i in range(len(descs)):
        if descs[i].tag == "Users":
            has_users = True
        if descs[i].tag == "Xy":
            has_xy = True
        if descs[i].tag == "Zoo":
            has_zoo = True
        if descs[i].tag == "Xz":
            has_xz = True
    assert_true(has_users, "tag title-cased from first segment")
    assert_true(has_xy, "case folding: rest lowercased")
    assert_true(has_zoo, "lowercase boundary z title-cased")
    assert_true(has_xz, "uppercase boundary Z lowercased")
    # the ROOT route derives an empty tag; the emitter must NOT emit
    # an empty tags array for it (observed on the emitted spec below)

    # path params are listed as required path parameters
    var json_str = emit_openapi_json(descs, "API", "1.0.0")

    assert_true(
        json_str.find('"operationId":"get_users_id_posts"') >= 0,
        "operationId sanitises braces and slashes",
    )
    assert_true(
        json_str.find('"tags":[""]') < 0,
        "no empty tag array",
    )
    assert_true(
        json_str.find('"name":"id"') >= 0,
        "path param listed",
    )
    assert_true(
        json_str.find('"in":"path"') >= 0,
        "path param in=path",
    )
    assert_true(
        json_str.find('"parameters":[]') < 0,
        "no empty parameters array",
    )

    # a body with ONLY optional fields emits no required array, and
    # the document stays valid JSON (comma joiners)
    var opt_field = FieldConfig.optional()
    opt_field.name = "memo"
    opt_field.type_name = "string"
    var all_opt = RouteDesc.new("post", "/notes", "Note", "notes")
    var f2 = List[FieldConfig]()
    f2.append(opt_field^)
    all_opt.body_schema(f2^)
    var routes2 = List[RouteDesc]()
    routes2.append(all_opt^)
    var bare = emit_openapi_json(routes2, "Bare", "1.0.0")
    var py = Python.evaluate(
        "lambda s: __import__('json').loads(s) is not None",
    )
    _ = py(bare)
    _ = py(json_str)
    _ = py(json_str)
    # a body WITH a required field: the comma joiner flip prepends
    # a comma to the first name — malformed JSON, caught by parse
    var req_field = FieldConfig.required()
    req_field.name = "status"
    req_field.type_name = "string"
    var opt2 = FieldConfig.optional()
    opt2.name = "memo"
    opt2.type_name = "string"
    var mixed = RouteDesc.new("post", "/tasks", "Create", "tasks")
    var f1 = List[FieldConfig]()
    f1.append(req_field^)
    f1.append(opt2^)
    mixed.body_schema(f1^)
    var routes3 = List[RouteDesc]()
    routes3.append(mixed^)
    var with_req = emit_openapi_json(routes3, "WithReq", "1.0.0")
    _ = py(with_req)
    assert_true(
        with_req.find('"required":["status"]') >= 0,
        "required array lists the required field",
    )
    assert_true(
        bare.find('"required":[]') < 0,
        "no empty required array",
    )





def test_path_params_and_ref_targets_content() raises:
    """Exact contents of the two byte scanners: the path template
    yields its parameter names in order, and the ref scanner yields
    the schema name inside the $ref prefix."""
    var params = _extract_path_params("/users/{id}/posts/{pid}")
    check(len(params) == 2, "two path params, got " + String(len(params)))
    check(params[0] == "id", "first param is id")
    check(params[1] == "pid", "second param is pid")

    var refs = _ref_targets('{"$ref":"#/components/schemas/Pet"}')
    check(len(refs) == 1, "one ref target")
    check(refs[0] == "Pet", "ref target is the schema name")
def _test_ref_tools() raises:
    """The $ref scanner and short-name helpers carry real weight.

    ``_short_name`` must split on the LAST dot — including a
    LEADING dot (byte index 0 boundary). ``_append_unique_refs``
    must collapse duplicates and keep distinct targets in order.
    """
    var py = Python.evaluate(
        "lambda s: __import__('json').loads(s) is not None",
    )
    _ = py("{}")  # sanity: the checker itself works

    # leading-dot boundary: r == 0 must still split
    assert_true(
        _short_name(".Item") == "Item",
        "leading dot splits at index 0",
    )
    assert_true(
        _short_name("blog.Item") == "Item",
        "last dot segment",
    )
    assert_true(
        _short_name("Item") == "Item",
        "no dot unchanged",
    )

    # duplicates collapse; distinct targets keep order
    var dst = List[String]()
    _append_unique_refs(
        '{"a":{"$ref":"#/components/schemas/Item"}}',
        dst,
    )
    _append_unique_refs(
        '{"x":{"$ref":"#/components/schemas/Item"},"y":{"$ref":"#/components/schemas/Item"}}',
        dst,
    )
    assert_true(
        len(dst) == 1 and dst[0] == "Item",
        "duplicate refs collapse",
    )
    _append_unique_refs(
        '{"z":{"$ref":"#/components/schemas/Order"}}',
        dst,
    )
    assert_true(
        len(dst) == 2 and dst[1] == "Order",
        "distinct ref appended in order",
    )

    # path-param extraction: normal placeholders are named, empty
    # braces contribute NOTHING (the >= start flip emits a nameless
    # "" parameter)
    var ps = _extract_path_params("/users/{id}/posts/{slug}")
    assert_true(
        len(ps) == 2 and ps[0] == "id" and ps[1] == "slug",
        "placeholders extracted in order",
    )
    var pe = _extract_path_params("/x/{}/y")
    assert_true(
        len(pe) == 0,
        "empty braces yield no parameter",
    )



struct _OptOnly:
    var a: Optional[String]
    var b: Optional[Int]

    def __init__(out self):
        self.a = None
        self.b = None


def _test_json_type_tools() raises:
    """Type-name mapping and substring helpers carry real weight.

    Empty ``List[]`` inner must NOT emit items; float SIMD must map
    to number (not integer) even at byte index 0; equal-length
    needles still match; an all-Optional struct emits NO required
    array at all.
    """
    assert_true(
        _json_type_of('List[]') == '{"type":"array"}',
        "empty list inner yields bare array",
    )
    assert_true(
        _json_type_of('SIMD[DType.float32, 1]') == '{"type":"number"}',
        "float SIMD maps to number at index 0",
    )
    assert_true(
        _json_type_of('Bool') == '{"type":"boolean"}',
        "Bool maps to boolean",
    )
    assert_true(
        _json_type_of('String') == '{"type":"string"}',
        "String maps to string",
    )
    assert_true(
        _json_type_of('SIMD[DType.int32, 1]') == '{"type":"integer"}',
        "int SIMD maps to integer",
    )
    assert_true(
        _sub_index("List[", "List[") == 0,
        "equal-length needle matches at 0",
    )
    assert_true(
        _sub_index("ab", "abc") == -1,
        "needle longer than hay is absent",
    )

    var schema = struct_json_schema[_OptOnly]()
    assert_true(
        schema.find('"required"') < 0,
        "all-optional struct has no required array",
    )
    assert_true(
        schema.find('"a"') >= 0,
        "optional fields still listed as properties",
    )



struct _Mixed:
    var name: String
    var note: Optional[Int]

    def __init__(out self):
        self.name = ""
        self.note = None


def _test_security_groups_refs() raises:
    """Grouping, security overrides and component validation."""
    var py = Python.evaluate(
        "lambda s: __import__('json').loads(s) is not None",
    )
    var py_one = Python.evaluate(
        "lambda s, n: s.count(n) == 1",
    )

    # tags: dedup + skip-empty; paths: group by template
    var routes = List[RouteDesc]()
    routes.append(RouteDesc.new("post", "/tasks", "Create", "tasks"))
    routes.append(RouteDesc.new("get", "/tasks", "List", "tasks"))
    routes.append(RouteDesc.new("get", "/health"))
    var spec = emit_openapi_json(routes, "A", "1.0.0")
    _ = py(spec)
    assert_true(
        spec.find('"tags":[{"name":"tasks"}]') >= 0,
        "tags deduped, empty skipped",
    )
    assert_true(
        py_one(spec, '"/tasks":{'),
        "path template grouped once",
    )

    # security overrides: empty list is public, pinned list ORs
    var routes2 = List[RouteDesc]()
    var pub = RouteDesc.new("get", "/open", "Open", "open")
    pub.auth(List[String]())
    routes2.append(pub^)
    var pinned = RouteDesc.new("get", "/vault", "Vault", "vault")
    var names = List[String]()
    names.append("apiKeyAuth")
    pinned.auth(names^)
    routes2.append(pinned^)
    var spec2 = emit_openapi_json(routes2, "B", "1.0.0")
    _ = py(spec2)
    assert_true(
        spec2.find('"security":[]') >= 0,
        "empty scheme list is public",
    )
    assert_true(
        spec2.find('"security":[{"apiKeyAuth":[]}]') >= 0,
        "pinned scheme listed",
    )

    # server url override, basic scheme, component joiner
    var routes3 = List[RouteDesc]()
    routes3.append(RouteDesc.new("get", "/x"))
    var comps = List[SchemaComponent]()
    comps.append(SchemaComponent("Item", '{"type":"object"}'))
    var schemes = List[SecurityScheme]()
    var basic = SecurityScheme(name="basicAuth")
    basic.http_scheme = "basic"
    schemes.append(basic^)
    var spec3 = emit_openapi_json(
        routes3,
        "C",
        "1.0.0",
        server_url="http://x:1",
        component_schemas=Optional(comps^),
        extra_schemes=Optional(schemes^),
    )
    _ = py(spec3)
    assert_true(
        spec3.find('"url":"http://x:1"') >= 0,
        "server url override kept",
    )
    assert_true(
        spec3.find('"scheme":"basic"') >= 0,
        "basic scheme kept",
    )
    assert_true(
        spec3.find('"scheme":"bearer"') >= 0,
        "bearer scheme kept",
    )
    assert_true(
        spec3.find('"scheme":"basic","bearerFormat"') < 0,
        "basic scheme gains no bearerFormat",
    )

    # duplicate component names and dangling refs must raise
    var dup = List[SchemaComponent]()
    dup.append(SchemaComponent("Item", '{"type":"object"}'))
    dup.append(SchemaComponent("Item", '{"type":"object"}'))
    var raised = False
    try:
        var routes4 = List[RouteDesc]()
        routes4.append(RouteDesc.new("get", "/y"))
        _ = emit_openapi_json(routes4, "D", "1.0.0", component_schemas=Optional(dup^))
    except:
        raised = True
    assert_true(raised, "duplicate component name raises")

    raised = False
    try:
        var routes5 = List[RouteDesc]()
        var dang = RouteDesc.new("get", "/z")
        dang.set_response_schema('{"$ref":"#/components/schemas/Missing"}')
        routes5.append(dang^)
        # register an UNRELATED component: the found-guard flip marks
        # the dangling ref found via the != comparison
        var reg = List[SchemaComponent]()
        reg.append(SchemaComponent("Item", '{"type":"object"}'))
        _ = emit_openapi_json(routes5, "E", "1.0.0", component_schemas=Optional(reg^))
    except:
        raised = True
    assert_true(raised, "dangling ref raises")

    # struct with required + optional fields: required joiner, parse
    var schema = struct_json_schema[_Mixed]()
    _ = py(schema)
    assert_true(
        schema.find('"required":["name"]') >= 0,
        "required joiner emits valid array",
    )

    # char index finds the target byte
    assert_true(
        _char_index("abc", ord('b'), 0) == 1,
        "char index finds target",
    )

def main() raises:
    print("=== OpenAPI Auto-Derivation Tests ===")
    _test_auto_route_descs()
    _test_emit_openapi_from_router()
    _test_declared_schema_becomes_request_body()
    _test_no_schema_route_has_no_request_body()
    _test_path_tag()
    _test_emit_json_has_security()
    _test_full_field_emission()
    _test_path_tags_and_params()
    _test_ref_tools()
    test_path_params_and_ref_targets_content()
    _test_json_type_tools()
    _test_security_groups_refs()
    print("=== All OpenAPI Auto-Derivation Tests PASSED ===")
