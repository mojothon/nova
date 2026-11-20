# ── GraphQL over HTTP tests ─────────────────────────────────────────
# Tests for nova.graphql.http: GraphQLHandler mounts a schema at
# POST /graphql and answers GraphQL-over-HTTP requests.

from std.python import Python, PythonObject
from json.prelude import Value, dumps, loads
from nova.graphql import GraphQLSchema, GraphQLHandler
from nova.graphql.http import _gql_http_cfg, _gql_state, _subscription_runtime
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
    # Parsed, not matched byte for byte: the envelope is rendered from a
    # json.Value since V2-14, so its separators are compact. The same
    # reason as _assert_error_envelope above — whitespace was never the
    # contract.
    var doc = loads(body.copy())
    _assert_true(
        String(doc["data"]["hello"]["name"].string_value()) == "World",
        "hello resolves: " + body,
    )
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
    var doc = loads(body.copy())
    _assert_true(
        dumps(doc["data"]["user"]["id"]) == "7",
        "operation B executed: " + body,
    )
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
    var doc = loads(body.copy())
    _assert_true(
        String(doc["data"]["setUser"]["name"].string_value()) == "Bob",
        "mutation resolves: " + body,
    )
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
    var d1 = loads(body_text(r1).copy())
    var d2 = loads(body_text(r2).copy())
    _assert_true(
        String(d1["data"]["hello"]["name"].string_value()) == "World"
            and dumps(d2["data"]["user"]["id"]) == "7",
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
    var v1 = loads(b1.copy())
    _assert_true(
        dumps(v1["data"]["user"]["id"]) == "9",
        "variable reached resolver: " + b1,
    )
    _assert_true(
        String(v1["data"]["user"]["name"].string_value()) == "N9",
        "@include(true) keeps field: " + b1,
    )

    var r2 = client.post(
        "/graphql",
        body=_str_to_bytes(
            '{"query":"query Q($id: Int!) { user(id: $id) { ...F } } '
            + 'fragment F on User { id name }",'
            + '"variables":{"id": 3}}'
        ),
    )
    var b2 = body_text(r2)
    var v2 = loads(b2.copy())
    _assert_true(
        String(v2["data"]["user"]["name"].string_value()) == "N3",
        "fragment spread over HTTP: " + b2,
    )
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
    var k = loads(b_keep.copy())
    _assert_true(
        dumps(k["data"]["user"]["id"]) == "7",
        "passing directive keeps field: " + b_keep,
    )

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
    var inline = loads(body.copy())
    _assert_true(
        String(inline["data"]["user"]["name"].string_value()) == "Alice",
        "matching field kept: " + body,
    )
    _assert_true(
        not _has_key(inline["data"]["user"].copy(), "id"),
        "mismatched inline group dropped: " + body,
    )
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
    var e1 = loads(b1.copy())
    _assert_true(
        e1["data"].is_null(), "data nulled on validation error: " + b1
    )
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
    var q = loads(body.copy())
    _assert_true(
        String(q["data"]["ping"].string_value()) == "pong",
        "query resolves to JSON: " + body,
    )
    _assert_true(body.find("event-stream") == -1, "no SSE for a query document")
    print("[OK] test_post_query_with_subscription_registered passed")


# ── Runner ─────────────────────────────────────────────────────────


def test_unmounted_state_cfg_and_runtime_singleton() raises:
    """The three sys-slot helpers had no unit witness.

    Every HTTP test mounts first, so ``_gql_state``'s unmounted raise,
    ``_gql_http_cfg``'s fallback defaults and its mounted-override
    precedence, and ``_subscription_runtime``'s exec-once caching all
    ran their OTHER branch or none at all.  This case runs FIRST in
    main, before anything mounts, and restores what it touches.
    """
    var b = Python.import_module("builtins")
    var sys_mod = Python.import_module("sys")

    # Unmounted state must refuse, loudly — the docstring names the fix.
    var raised = False
    var detail = ""
    try:
        _ = _gql_state()
    except e:
        raised = True
        detail = String(e)
    _assert_true(raised, "an unmounted state raises")
    _assert_true(
        detail.find("not mounted") >= 0,
        "the error names the fix: got " + detail,
    )

    # The cfg fallback: unmounted reads are the documented defaults.
    var cfg = _gql_http_cfg()
    _assert_true(
        Int(py=Python.int(cfg["poll_ms"])) == 1000,
        "the fallback poll_ms default is 1000",
    )
    _assert_true(
        Int(py=Python.int(cfg["max_ms"])) == 0,
        "the fallback max_ms default is 0 (no lifetime cap)",
    )

    # A mounted cfg overrides the fallback (register_routes writes it).
    var mounted = Python.dict()
    _ = mounted.__setitem__("poll_ms", value=PythonObject(250))
    _ = mounted.__setitem__("max_ms", value=PythonObject(5000))
    _ = b.setattr(sys_mod, "_nova_graphql_http", mounted)
    cfg = _gql_http_cfg()
    _assert_true(
        Int(py=Python.int(cfg["poll_ms"])) == 250,
        "a mounted cfg wins over the fallback",
    )
    _assert_true(
        Int(py=Python.int(cfg["max_ms"])) == 5000,
        "both fields come from the mount",
    )

    # The subscription runtime execs ONCE: two resolutions hand back
    # the same cached runtime, not two freshly exec-ed modules.
    var r1 = _subscription_runtime()
    var r2 = _subscription_runtime()
    _assert_true(
        Int(py=Python.int(b.id(r1["run"]))) == Int(py=Python.int(b.id(r2["run"]))),
        "the runtime is cached: same callable twice",
    )
    _assert_true(
        Int(py=Python.int(b.id(r1))) == Int(py=Python.int(b.id(r2))),
        "the same dict is cached on sys",
    )

    # Restore the cfg slot so later cases see the pre-mount state.
    _ = b.delattr(sys_mod, "_nova_graphql_http")
    print("[OK] test_unmounted_state_cfg_and_runtime_singleton")


def main() raises:
    test_unmounted_state_cfg_and_runtime_singleton()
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
