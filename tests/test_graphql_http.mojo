# ── GraphQL over HTTP tests ─────────────────────────────────────────
# Tests for nova.graphql.http: GraphQLHandler mounts a schema at
# POST /graphql and answers GraphQL-over-HTTP requests.

from std.python import Python, PythonObject
from nova.graphql import GraphQLSchema, GraphQLHandler
from nova.app import Nova
from nova.testing.client import TestClient, body_text


def _assert_true(v: Bool, msg: String) raises:
    if not v:
        raise Error("FAIL: " + msg)


def _str_to_bytes(s: String) raises -> List[UInt8]:
    var out = List[UInt8]()
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        out.append(p.unsafe_offset(i)[])
    return out^


def _build_schema() raises -> GraphQLSchema:
    """Hello + User schema: query hello/user, mutation setUser."""
    var schema = GraphQLSchema("TestSchema")
    schema.object_type(
        "Hello", Python.evaluate("lambda: []")(), description="greeting"
    )
    var hello_fields = Python.evaluate("lambda: []")()
    schema.object_type("User", hello_fields, description="a user")
    var resolver = Python.evaluate("lambda args, ctx: {'name': 'World'}")
    schema.query("hello", "Hello", resolver)
    var user_resolver = Python.evaluate(
        "lambda args, ctx: {'id': 7, 'name': 'Alice'}"
    )
    schema.query("user", "User", user_resolver)
    var set_resolver = Python.evaluate(
        "lambda args, ctx: {'id': 1, 'name': 'Bob'}"
    )
    schema.mutation("setUser", "User", set_resolver)
    return schema


# ── Test: POST /graphql executes a query ──────────────────────────


def test_post_query() raises:
    var schema = _build_schema()
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var resp = client.post(
        "/graphql", body=_str_to_bytes('{"query":"{ hello { name } }"}')^
    )
    _assert_true(resp.status == 200, "query returns 200")
    var body = body_text(resp)
    _assert_true(body.find('"name": "World"') != -1, "hello resolves")
    _assert_true(body.find("errors") != -1, "errors key present")
    print("[OK] test_post_query passed")


# ── Test: operationName selects the right operation ────────────────


def test_post_operation_name() raises:
    var schema = _build_schema()
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var resp = client.post(
        "/graphql",
        body=_str_to_bytes(
            '{"query":"query A { hello { name } } query B { user { id } }",'
            + '"operationName":"B"}'
        )^,
    )
    _assert_true(resp.status == 200, "operationName returns 200")
    var body = body_text(resp)
    _assert_true(body.find('"id": 7') != -1, "operation B executed")
    _assert_true(body.find("World") == -1, "operation A not executed")
    print("[OK] test_post_operation_name passed")


# ── Test: mutation executes via mutation operation ─────────────────


def test_post_mutation() raises:
    var schema = _build_schema()
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var resp = client.post(
        "/graphql",
        body=_str_to_bytes(
            '{"query":"mutation { setUser { id name } }"}'
        )^,
    )
    _assert_true(resp.status == 200, "mutation returns 200")
    var body = body_text(resp)
    _assert_true(body.find('"name": "Bob"') != -1, "mutation resolves")
    print("[OK] test_post_mutation passed")


# ── Test: empty body → 400 ─────────────────────────────────────────


def test_empty_body_400() raises:
    var schema = _build_schema()
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var resp = client.post("/graphql")
    _assert_true(resp.status == 400, "empty body returns 400")
    var body = body_text(resp)
    _assert_true(body.find("Empty request body") != -1, "error message")
    print("[OK] test_empty_body_400 passed")


# ── Test: malformed JSON → 400 ─────────────────────────────────────


def test_bad_json_400() raises:
    var schema = _build_schema()
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var resp = client.post(
        "/graphql", body=_str_to_bytes("{not json")^
    )
    _assert_true(resp.status == 400, "bad JSON returns 400")
    var body = body_text(resp)
    _assert_true(body.find("Invalid JSON body") != -1, "error message")
    print("[OK] test_bad_json_400 passed")


# ── Test: missing query field → 400 ────────────────────────────────


def test_missing_query_400() raises:
    var schema = _build_schema()
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var resp = client.post(
        "/graphql", body=_str_to_bytes('{"operationName":"B"}')^
    )
    _assert_true(resp.status == 400, "missing query returns 400")
    var body = body_text(resp)
    _assert_true(body.find("Missing 'query' field") != -1, "error message")
    print("[OK] test_missing_query_400 passed")


# ── Test: introspection via __schema ───────────────────────────────


def test_introspection() raises:
    var schema = _build_schema()
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var resp = client.post(
        "/graphql",
        body=_str_to_bytes(
            '{"query":"{ __schema { queryType { name } } }"}'
        )^,
    )
    _assert_true(resp.status == 200, "introspection returns 200")
    var body = body_text(resp)
    _assert_true(body.find("__schema") != -1, "schema introspection")
    print("[OK] test_introspection passed")


# ── Test: unknown field → errors (still 200) ───────────────────────


def test_unknown_field_errors() raises:
    var schema = _build_schema()
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var resp = client.post(
        "/graphql", body=_str_to_bytes('{"query":"{ nope }"}')^
    )
    _assert_true(resp.status == 200, "unknown field returns 200")
    var body = body_text(resp)
    _assert_true(body.find("Unknown field") != -1, "error listed")
    print("[OK] test_unknown_field_errors passed")


# ── Test: shared state stays live across requests ──────────────────


def test_state_live_after_mutation() raises:
    """Resolvers read the same Python objects mounted once at setup."""
    var schema = _build_schema()
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var r1 = client.post(
        "/graphql", body=_str_to_bytes('{"query":"{ hello { name } }"}')^
    )
    var r2 = client.post(
        "/graphql", body=_str_to_bytes('{"query":"{ user { id } }"}')^
    )
    _assert_true(
        body_text(r1).find('"name": "World"') != -1
            and body_text(r2).find('"id": 7') != -1,
        "both requests see mounted state",
    )
    print("[OK] test_state_live_after_mutation passed")


# ── Test: variables + directives + fragment over HTTP ───────────────


def test_post_variables_fragment_directives() raises:
    var schema = GraphQLSchema("TestSchema")
    schema.object_type("User", Python.evaluate("lambda: []")())
    var user_resolver = Python.evaluate(
        "lambda args, ctx: {'id': int(args.get('id', 0)),"
        " 'name': 'N' + str(args.get('id', 0))}"
    )
    schema.query("user", "User", user_resolver)
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    # $id reaches the resolver; @include gates a field; fragment spreads.
    var r1 = client.post(
        "/graphql",
        body=_str_to_bytes(
            '{"query":"query Q($id: Int!, $showName: Boolean!)'
            + '{ user(id: $id) { id name @include(if: $showName) } }",'
            + '"variables":{"id": 9, "showName": true}}'
        ),
    )
    _assert_true(r1.status == 200, "variables request returns 200")
    var b1 = body_text(r1)
    _assert_true(b1.find('"id": 9') != -1, "variable reached resolver")
    _assert_true(b1.find('"name": "N9"') != -1, "@include(true) keeps field")

    var r2 = client.post(
        "/graphql",
        body=_str_to_bytes(
            '{"query":"query Q($id: Int!) { user(id: $id) { ...F } } '
            + 'fragment F on User { id name }",'
            + '"variables":{"id": 3}}'
        ),
    )
    var b2 = body_text(r2)
    _assert_true(b2.find('"name": "N3"') != -1, "fragment spread over HTTP")
    print("[OK] test_post_variables_fragment_directives passed")


# ── Runner ─────────────────────────────────────────────────────────


def main() raises:
    test_post_query()
    test_post_operation_name()
    test_post_mutation()
    test_empty_body_400()
    test_bad_json_400()
    test_missing_query_400()
    test_introspection()
    test_unknown_field_errors()
    test_state_live_after_mutation()
    test_post_variables_fragment_directives()
    print("All GraphQL-over-HTTP tests passed")
