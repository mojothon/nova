# ── GraphQL over HTTP tests ─────────────────────────────────────────
# Tests for nova.graphql.http: GraphQLHandler mounts a schema at
# POST /graphql and answers GraphQL-over-HTTP requests.

from std.python import Python, PythonObject
from json.prelude import Value, loads
from nova.graphql import GraphQLSchema, GraphQLHandler
from nova.app import Nova
from nova.http import Response
from nova.http.cancel import Cancel
from nova.testing.client import TestClient, body_text


def _assert_true(v: Bool, msg: String) raises:
    if not v:
        raise Error("FAIL: " + msg)


def _has_key(v: Value, key: String) raises -> Bool:
    var keys = v.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def _assert_error_envelope(body: String, expected: String) raises:
    """The 400 envelope: ``{"errors": [{"message": expected}]}`` and no data.

    Asserted against the parsed document rather than its printed form.
    This envelope is built as a ``json.Value``, so how it serializes
    (compact separators) is this side's business — whitespace was never
    the contract. Its *shape* is the contract, so every level is checked.
    The absent ``data`` key is what separates the wire-only envelope from
    the execution result, whose ``data`` still comes from the resolver.
    """
    var root = loads(body.copy())
    _assert_true(root.is_object(), "envelope is a JSON object: " + body)
    _assert_true(_has_key(root, "errors"), "envelope carries errors: " + body)
    _assert_true(
        not _has_key(root, "data"),
        "wire-only envelope carries no data: " + body,
    )
    var errors = root["errors"]
    _assert_true(errors.is_array(), "errors is an array: " + body)
    _assert_true(errors.array_count() == 1, "exactly one error: " + body)
    var items = errors.array_items()
    var first = items[0].copy()
    _assert_true(first.is_object(), "error entry is an object: " + body)
    _assert_true(_has_key(first, "message"), "error entry has a message: " + body)
    var got = String(first["message"].string_value())
    _assert_true(got == expected, "error message is " + expected + ": " + got)


def _str_to_bytes(s: String) raises -> List[UInt8]:
    var out = List[UInt8]()
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        out.append(p.unsafe_offset(i)[])
    return out^


def _count_sub(haystack: String, needle: String) raises -> Int:
    """Count non-overlapping occurrences of *needle* in *haystack*."""
    var n = Int(0)
    var at = haystack.find(needle)
    while at >= 0:
        n += 1
        at = haystack.find(needle, at + needle.byte_length())
    return n


def _drain_stream(mut resp: Response) raises -> String:
    """Drain a streaming response's ``body_stream`` into one String."""
    var out = String()
    var src = resp.body_stream.take()
    var cancel = Cancel.never()
    while True:
        var maybe = src.next(cancel)
        if not maybe:
            break
        var chunk = maybe.value().copy()
        for i in range(len(chunk)):
            out += chr(Int(chunk[i]))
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
        "/graphql", body=_str_to_bytes('{"query":"{ hello { name } }"}')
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
        ),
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
        ),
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
    _assert_error_envelope(body, "Empty request body")
    print("[OK] test_empty_body_400 passed")


# ── Test: malformed JSON → 400 ─────────────────────────────────────


def test_bad_json_400() raises:
    var schema = _build_schema()
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var resp = client.post(
        "/graphql", body=_str_to_bytes("{not json")
    )
    _assert_true(resp.status == 400, "bad JSON returns 400")
    var body = body_text(resp)
    _assert_error_envelope(body, "Invalid JSON body")
    print("[OK] test_bad_json_400 passed")


# ── Test: missing query field → 400 ────────────────────────────────


def test_missing_query_400() raises:
    var schema = _build_schema()
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var resp = client.post(
        "/graphql", body=_str_to_bytes('{"operationName":"B"}')
    )
    _assert_true(resp.status == 400, "missing query returns 400")
    var body = body_text(resp)
    _assert_error_envelope(body, "Missing 'query' field")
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
        ),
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
        "/graphql", body=_str_to_bytes('{"query":"{ nope }"}')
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
        "/graphql", body=_str_to_bytes('{"query":"{ hello { name } }"}')
    )
    var r2 = client.post(
        "/graphql", body=_str_to_bytes('{"query":"{ user { id } }"}')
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


# ── Test: registered custom directive gates a field over HTTP ──────


def test_post_custom_directive() raises:
    var schema = GraphQLSchema("TestSchema")
    schema.object_type("User", Python.evaluate("lambda: []")())
    var user_resolver = Python.evaluate(
        "lambda args, ctx: {'id': 7, 'name': 'Alice'}"
    )
    schema.query("user", "User", user_resolver)
    var locs = Python.list()
    _ = locs.append("FIELD")
    var handler = Python.evaluate(
        "lambda args, ctx: args.get('only') == 'yes'"
    )
    schema.directive("secret", locs, handler)
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var r_keep = client.post(
        "/graphql",
        body=_str_to_bytes(
            '{"query":"{ user @secret(only: \\"no\\") { id } }"}'
        ),
    )
    _assert_true(r_keep.status == 200, "directive request returns 200")
    var b_keep = body_text(r_keep)
    _assert_true(b_keep.find('"id": 7') != -1, "passing directive keeps field")

    var r_drop = client.post(
        "/graphql",
        body=_str_to_bytes(
            '{"query":"{ user @secret(only: \\"yes\\") { id } }"}'
        ),
    )
    _assert_true(r_drop.status == 200, "gated request still returns 200")
    var b_drop = body_text(r_drop)
    _assert_true(b_drop.find('"id"') == -1, "denying directive drops field")
    print("[OK] test_post_custom_directive passed")


# ── Test: inline type condition filters over HTTP ──────────────────


def test_post_inline_type_condition() raises:
    var schema = GraphQLSchema("TestSchema")
    schema.object_type("User", Python.evaluate("lambda: []")())
    schema.object_type("Admin", Python.evaluate("lambda: []")())
    var user_resolver = Python.evaluate(
        "lambda args, ctx: {'id': 7, 'name': 'Alice'}"
    )
    schema.query("user", "User", user_resolver)
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var resp = client.post(
        "/graphql",
        body=_str_to_bytes(
            '{"query":"{ user { ... on Admin { id } name } }"}'
        ),
    )
    _assert_true(resp.status == 200, "type-condition request returns 200")
    var body = body_text(resp)
    _assert_true(body.find('"name": "Alice"') != -1, "matching field kept")
    _assert_true(body.find('"id": 7') == -1, "mismatched inline group dropped")
    print("[OK] test_post_inline_type_condition passed")


# ── Test: subscription documents open an SSE stream ────────────────


def _subscription_schema() raises -> Tuple[GraphQLSchema, PythonObject]:
    """Ping query + a counting 'ticks' subscription (cursor-driven).

    The second element is a Python list that records every poller call,
    so tests can assert the loop polls more than once.
    """
    var schema = GraphQLSchema("TestSchema")
    schema.object_type("User", Python.evaluate("lambda: []")())
    var ping = Python.evaluate("lambda args, ctx: 'pong'")
    schema.query("ping", "String", ping)
    var calls = Python.list()
    var poller = Python.evaluate(
        "lambda c: (lambda args, ctx, cursor: "
        "(c.append(cursor), {'events': [{'data': {'seq': (cursor or 0) + 1}}], "
        "'cursor': (cursor or 0) + 1})[1])"
    )(calls)
    schema.subscription("ticks", "Int", poller)
    return schema^, calls


def test_post_subscription_sse() raises:
    var pair = _subscription_schema()
    var schema = pair[0]
    var calls = pair[1]
    var gql = GraphQLHandler(
        schema^, subscription_poll_ms=15, subscription_max_ms=250
    )
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var resp = client.post(
        "/graphql",
        body=_str_to_bytes('{"query":"subscription { ticks }"}'),
    )
    _assert_true(resp.status == 200, "subscription returns 200")
    var ct = resp.headers.get("Content-Type")
    _assert_true(ct.find("text/event-stream") != -1, "SSE content type")
    var body = _drain_stream(resp)
    _assert_true(len(calls) >= 2, "poller polled repeatedly")
    _assert_true(body.find("event: ticks") != -1, "event frame names the field")
    _assert_true(_count_sub(body, "data: {") >= 2, "multiple polled data frames")
    _assert_true(body.find('"seq": 2') != -1, "cursor advanced across polls")
    _assert_true(body.find("event: complete") != -1, "closing complete frame")
    print("[OK] test_post_subscription_sse passed")


def test_post_subscription_validation() raises:
    var pair = _subscription_schema()
    var schema = pair[0]
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var r1 = client.post(
        "/graphql",
        body=_str_to_bytes('{"query":"subscription { nope }"}'),
    )
    _assert_true(r1.status == 200, "validation failure returns 200")
    var b1 = body_text(r1)
    _assert_true(b1.find('"data": null') != -1, "data nulled on validation error")
    _assert_true(b1.find("Unknown field: nope") != -1, "message names field")
    _assert_true(b1.find("event-stream") == -1, "no SSE on validation error")

    var r2 = client.post(
        "/graphql",
        body=_str_to_bytes(
            '{"query":"subscription A { ticks } subscription B { ticks }"}'
        ),
    )
    var b2 = body_text(r2)
    _assert_true(
        b2.find("Must provide operation name") != -1,
        "anonymous multi-operation subscription rejected",
    )
    print("[OK] test_post_subscription_validation passed")


def test_post_query_with_subscription_registered() raises:
    var pair = _subscription_schema()
    var schema = pair[0]
    var gql = GraphQLHandler(schema^)
    var app = Nova()
    gql.register_routes(app)
    var client = TestClient.from_app(app)

    var resp = client.post(
        "/graphql", body=_str_to_bytes('{"query":"{ ping }"}')
    )
    _assert_true(resp.status == 200, "query still works alongside subscriptions")
    var body = body_text(resp)
    _assert_true(body.find('"ping": "pong"') != -1, "query resolves to JSON")
    _assert_true(body.find("event-stream") == -1, "no SSE for a query document")
    print("[OK] test_post_query_with_subscription_registered passed")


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
    test_post_custom_directive()
    test_post_inline_type_condition()
    test_post_subscription_sse()
    test_post_subscription_validation()
    test_post_query_with_subscription_registered()
    print("All GraphQL-over-HTTP tests passed")
