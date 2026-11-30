# ── GraphQL tests ────────────────────────────────────────────────────
# Tests for schema definition, type system, query execution, and introspection.

from std.python import Python, PythonObject
from json.prelude import dumps
from nova.graphql.parser import GraphQLLimits, _parse_document, _tokenize
from nova.graphql.http import _gql_http_cfg, _gql_state, _subscription_runtime
from nova.graphql.types import (
    _ExecutionBudget,
    _type_is_scalar,
    _budget_free,
    _budget_new,
    _budget_node,
    _validate_input,
)

from nova.graphql import (
    GraphQLSchema,
    TypeKind,
    FieldDef,
    ObjectType,
    EnumType,
    InputType,
)


# ── Helpers ─────────────────────────────────────────────────────────


def _assert_true(v: Bool, msg: String) raises:
    if not v:
        raise Error("FAIL: " + msg)

def _assert_equal_int(a: Int, b: Int, msg: String) raises:
    if a != b:
        raise Error("FAIL: " + msg)

def _assert_equal_str(a: String, b: String, msg: String) raises:
    if a != b:
        raise Error("FAIL: " + msg)

def _is_none(obj: PythonObject) raises -> Bool:
    return Int(py=Python.int(
        Python.evaluate("lambda o: int(o is None)")(obj)
    )) != 0


# ── Tests: TypeKind ─────────────────────────────────────────────────


def test_type_kind_scalar() raises:
    var tk = TypeKind.scalar()
    _assert_equal_str(tk.value, "SCALAR", "scalar kind")
    print("[OK] test_type_kind_scalar passed")


def test_type_kind_object() raises:
    var tk = TypeKind.object_()
    _assert_equal_str(tk.value, "OBJECT", "object kind")
    print("[OK] test_type_kind_object passed")


def test_type_kind_enum() raises:
    var tk = TypeKind.enum_()
    _assert_equal_str(tk.value, "ENUM", "enum kind")
    print("[OK] test_type_kind_enum passed")


# ── Tests: FieldDef ─────────────────────────────────────────────────


def test_field_def_string() raises:
    var f = FieldDef.string("name")
    _assert_equal_str(f.name, "name", "field name")
    _assert_equal_str(f.type_name, "String", "field type")
    print("[OK] test_field_def_string passed")


def test_field_def_int() raises:
    var f = FieldDef.int("age")
    _assert_equal_str(f.name, "age", "field name")
    _assert_equal_str(f.type_name, "Int", "field type")
    print("[OK] test_field_def_int passed")


def test_field_def_non_null() raises:
    var f = FieldDef.string("email")
    f.non_null()
    _assert_true(f.is_non_null, "is non-null")
    print("[OK] test_field_def_non_null passed")


def test_field_def_to_py() raises:
    var f = FieldDef.string("title")
    var py = f.to_py()
    _assert_equal_str(String(py["name"]), "title", "py name")
    _assert_equal_str(String(py["type"]), "String", "py type")
    var n = Int(py=Python.int(py["is_list"]))
    _assert_equal_int(n, 0, "not list")
    print("[OK] test_field_def_to_py passed")


# ── Tests: Schema ───────────────────────────────────────────────────


def test_schema_create() raises:
    var schema = GraphQLSchema("demo")
    _assert_equal_str(schema.name, "demo", "schema name")
    print("[OK] test_schema_create passed")


def test_schema_object_type() raises:
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("name").to_py())
    _ = fields.append(FieldDef.int("age").to_py())
    schema.object_type("User", fields, "A user type")
    _assert_true(len(schema.types) > 0, "types registered")
    print("[OK] test_schema_object_type passed")


def test_schema_enum_type() raises:
    var schema = GraphQLSchema("demo")
    var values = Python.list()
    _ = values.append("ACTIVE")
    _ = values.append("INACTIVE")
    schema.enum_type("Status", values)
    _assert_true(len(schema._enum_defs) > 0, "enum registered")
    print("[OK] test_schema_enum_type passed")


# ── Resolver function for test query ────────────────────────────────


def _users_resolver(args: PythonObject, ctx: PythonObject) raises -> PythonObject:
    var users = Python.list()
    var u1 = Python.dict()
    _ = u1.__setitem__("id", value=Python.int(1))
    _ = u1.__setitem__("name", value=PythonObject("Alice"))
    _ = u1.__setitem__("email", value=PythonObject("alice@x.com"))
    _ = u1.__setitem__("age", value=Python.int(30))
    _ = users.append(u1)
    var u2 = Python.dict()
    _ = u2.__setitem__("id", value=Python.int(2))
    _ = u2.__setitem__("name", value=PythonObject("Bob"))
    _ = u2.__setitem__("email", value=PythonObject("bob@x.com"))
    _ = u2.__setitem__("age", value=Python.int(25))
    _ = users.append(u2)
    return users


# ── Tests: Query execution ──────────────────────────────────────────


def test_schema_query_execution() raises:
    var schema = GraphQLSchema("demo")

    var fields = Python.list()
    _ = fields.append(FieldDef.id("id").to_py())
    _ = fields.append(FieldDef.string("name").to_py())
    _ = fields.append(FieldDef.string("email").to_py())
    _ = fields.append(FieldDef.int("age").to_py())
    schema.object_type("User", fields)

    var resolver_fn = Python.evaluate(
        "lambda a,c: [{'id':1,'name':'Alice','email':'alice@x.com','age':30},"
        "{'id':2,'name':'Bob','email':'bob@x.com','age':25}]"
    )
    schema.query("users", "[User]", resolver_fn)

    var result = schema.execute("{ users { name email } }", Python.dict())
    _assert_true(not _is_none(result), "result not None")

    var data = result["data"]
    _assert_true(not _is_none(data), "data not None")

    var users = data["users"]
    _assert_true(not _is_none(users), "users not None")
    _assert_equal_int(len(users), 2, "2 users")
    _assert_equal_str(String(users[0]["name"]), "Alice", "first user name")
    _assert_equal_str(String(users[1]["name"]), "Bob", "second user name")
    print("[OK] test_schema_query_execution passed")


def test_schema_introspection() raises:
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("name").to_py())
    schema.object_type("User", fields)

    var resolver_fn = Python.evaluate("lambda a,c: []")
    schema.query("users", "[User]", resolver_fn)

    var result = schema.execute("{ __schema }", Python.dict())
    var data = result["data"]
    var intro = data["__schema"]
    _assert_true(not _is_none(intro), "introspection not None")
    var types = intro["types"]
    _assert_true(len(types) > 0, "types list non-empty")
    print("[OK] test_schema_introspection passed")


def test_schema_typename() raises:
    var schema = GraphQLSchema("test-app")
    var result = schema.execute("{ __typename }", Python.dict())
    var data = result["data"]
    # __typename is the *type* name of the enclosing object (the root
    # operation type per the spec), not the schema's metadata name.
    _assert_equal_str(String(data["__typename"]), "Query", "typename is the root type")
    print("[OK] test_schema_typename passed")


# ── Tests: SDL generation ──────────────────────────────────────────


def test_to_sdl() raises:
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("name").to_py())
    _ = fields.append(FieldDef.int("age").to_py())
    schema.object_type("User", fields, "A user")

    var resolver_fn = Python.evaluate("lambda a,c: []")
    schema.query("users", "[User!", resolver_fn)

    var sdl = schema.to_sdl()
    _assert_true(sdl.byte_length() > 0, "SDL non-empty")
    var found = Int(py=Python.int(
        Python.evaluate("lambda s: int(s.find('type User') != -1)")(PythonObject(sdl))
    ))
    _assert_true(found != 0, "SDL contains type User")
    print("[OK] test_to_sdl passed")


def _sdl_contains(sdl: String, needle: String) raises -> Bool:
    return Int(py=Python.int(
        Python.evaluate("lambda s, n: int(n in s)")(PythonObject(sdl), PythonObject(needle))
    )) != 0


def test_to_sdl_includes_subscription() raises:
    """A registered subscription shows up in the SDL: root entry, type, field.

    GraphiQL builds its documentation pane from the SDL.  Subscriptions are
    implemented over the SSE channel, but with no ``subscription: Subscription``
    line and no ``type Subscription`` block they are invisible in the explorer —
    the feature looks absent even though it works.  Introspection has the same
    hole: without the root field it cannot advertise the operation either.
    """
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("name").to_py())
    schema.object_type("User", fields, "A user")
    var poller = Python.evaluate(
        "lambda a, c, cur: {'events': [], 'cursor': None}"
    )
    schema.subscription("ticker", "String!", poller)

    var sdl = schema.to_sdl()
    _assert_true(
        _sdl_contains(sdl, "subscription: Subscription"), "SDL schema root"
    )
    _assert_true(
        _sdl_contains(sdl, "type Subscription {"), "SDL subscription type"
    )
    _assert_true(
        _sdl_contains(sdl, "ticker: String!"), "SDL subscription field"
    )
    print("[OK] test_to_sdl_includes_subscription passed")


def test_to_sdl_omits_subscription_when_absent() raises:
    """No subscriptions registered → no ``type Subscription`` block.

    The SDL must not advertise an empty root: a client that sees
    ``subscription: Subscription`` will try the operation and get
    "no such type" back.
    """
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("name").to_py())
    schema.object_type("User", fields, "A user")
    var sdl = schema.to_sdl()
    _assert_true(
        not _sdl_contains(sdl, "subscription: Subscription"),
        "no subscription root when unused",
    )
    _assert_true(
        not _sdl_contains(sdl, "type Subscription"), "no subscription type"
    )
    print("[OK] test_to_sdl_omits_subscription_when_absent passed")


def test_introspection_reports_subscription_type() raises:
    """Introspection advertises ``subscriptionType`` with the field.

    SDL and introspection are the two ways a client discovers operations;
    with subscriptions absent from both, a working feature is undiscoverable
    (and GraphiQL shows no subscription entry at all).
    """
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("name").to_py())
    schema.object_type("User", fields, "A user")
    var poller = Python.evaluate(
        "lambda a, c, cur: {'events': [], 'cursor': None}"
    )
    schema.subscription("ticker", "String!", poller)

    var res = schema._introspect_schema()
    var probe = Python.evaluate(
        "lambda r: int("
        "'subscriptionType' in r['data']['__schema']"
        " and r['data']['__schema']['subscriptionType']['name'] == 'Subscription'"
        " and 'ticker' in r['data']['__schema']['subscriptionType']['fields'])"
    )
    _assert_true(
        Int(py=Python.int(probe(res))) != 0,
        "introspection reports subscriptionType with ticker",
    )
    print("[OK] test_introspection_reports_subscription_type passed")


def test_introspection_omits_subscription_type_when_absent() raises:
    """No subscriptions → no ``subscriptionType`` key (null, not empty)."""
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("name").to_py())
    schema.object_type("User", fields, "A user")
    var res = schema._introspect_schema()
    var probe = Python.evaluate(
        "lambda r: int('subscriptionType' in r['data']['__schema'])"
    )
    _assert_true(
        Int(py=Python.int(probe(res))) == 0,
        "no subscriptionType when unused",
    )
    print("[OK] test_introspection_omits_subscription_type_when_absent passed")


# ── Tests: Empty query ──────────────────────────────────────────────


def test_empty_query() raises:
    var schema = GraphQLSchema("demo")
    var result = schema.execute("", Python.dict())
    var errors = result["errors"]
    _assert_true(len(errors) > 0, "errors on empty query")
    print("[OK] test_empty_query passed")


def test_unknown_field() raises:
    var schema = GraphQLSchema("demo")
    var result = schema.execute("{ nonexistent { id } }", Python.dict())
    var errors = result["errors"]
    _assert_true(len(errors) > 0, "errors on unknown field")
    print("[OK] test_unknown_field passed")


# ── Tests: Nested selection ─────────────────────────────────────────


def test_nested_selection() raises:
    var schema = GraphQLSchema("demo")
    var user_fields = Python.list()
    _ = user_fields.append(FieldDef.string("name").to_py())
    _ = user_fields.append(FieldDef.int("age").to_py())
    _ = user_fields.append(FieldDef("posts", "[Post]").to_py())
    schema.object_type("User", user_fields)
    var post_fields = Python.list()
    _ = post_fields.append(FieldDef.string("title").to_py())
    schema.object_type("Post", post_fields)
    var resolver_fn = Python.evaluate(
        "lambda a,c: [{'name':'Alice','age':30,"
        "'posts':[{'title':'Hello'},{'title':'World'}]},"
        "{'name':'Bob','age':25,'posts':[]}]"
    )
    schema.query("users", "[User]", resolver_fn)

    var result = schema.execute(
        "{ users { name posts { title } } }", Python.dict()
    )
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "no errors")
    var data = result["data"]
    var users = data["users"]
    _assert_equal_int(len(users), 2, "2 users")
    _assert_equal_str(String(users[0]["name"]), "Alice", "first user name")
    var posts = users[0]["posts"]
    _assert_equal_int(len(posts), 2, "2 posts")
    _assert_equal_str(String(posts[0]["title"]), "Hello", "nested title")
    print("[OK] test_nested_selection passed")


# ── Tests: Mutation ─────────────────────────────────────────────────


def test_mutation_execution() raises:
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.id("id").to_py())
    _ = fields.append(FieldDef.string("name").to_py())
    schema.object_type("User", fields)
    var create_resolver = Python.evaluate(
        "lambda a,c: {'id': 99, 'name': a.get('name', 'anon')}"
    )
    schema.mutation("createUser", "User", create_resolver)

    # Mutation must NOT be reachable from a query operation
    var qr = schema.execute("{ createUser { id } }", Python.dict())
    var qerr = qr["errors"]
    _assert_true(len(qerr) > 0, "mutation not in query root")

    # Mutation operation resolves correctly
    var result = schema.execute(
        'mutation { createUser(name: "Alice") { id name } }', Python.dict()
    )
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "no mutation errors")
    var data = result["data"]
    var u = data["createUser"]
    _assert_equal_int(Int(py=Python.int(u["id"])), 99, "created id")
    _assert_equal_str(String(u["name"]), "Alice", "created name")
    print("[OK] test_mutation_execution passed")


# ── Tests: Field arguments ──────────────────────────────────────────


def test_query_args() raises:
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("name").to_py())
    schema.object_type("User", fields)
    var user_resolver = Python.evaluate(
        "lambda a,c: {'name': 'User' + str(a.get('id', 0))}"
    )
    schema.query("user", "User", user_resolver)

    var result = schema.execute("{ user(id: 7) { name } }", Python.dict())
    var data = result["data"]
    var u = data["user"]
    _assert_equal_str(String(u["name"]), "User7", "arg reached resolver")
    print("[OK] test_query_args passed")


# ── Tests: Multiple top-level fields ────────────────────────────────


def test_multi_top_fields() raises:
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("name").to_py())
    schema.object_type("User", fields)
    var users_resolver = Python.evaluate("lambda a,c: [{'name':'A'},{'name':'B'}]")
    schema.query("users", "[User]", users_resolver)
    var total_resolver = Python.evaluate("lambda a,c: 2")
    schema.query("total", "Int", total_resolver)

    var result = schema.execute("{ users { name } total }", Python.dict())
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "no errors")
    var data = result["data"]
    var users = data["users"]
    _assert_equal_int(len(users), 2, "users field present")
    _assert_equal_int(Int(py=Python.int(data["total"])), 2, "total scalar field")
    print("[OK] test_multi_top_fields passed")


# ── Tests: Named operations ─────────────────────────────────────────


def test_named_operation() raises:
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("name").to_py())
    schema.object_type("User", fields)
    var users_resolver = Python.evaluate("lambda a,c: [{'name':'Alice'}]")
    schema.query("users", "[User]", users_resolver)

    var doc = "query GetUsers { users { name } } mutation M { nope { x } }"
    var result = schema.execute_operation(doc, "GetUsers", Python.dict())
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "named query runs")
    var data = result["data"]
    var users = data["users"]
    _assert_equal_int(len(users), 1, "named query operation")

    var bad = schema.execute_operation(doc, "Nope", Python.dict())
    var errs = bad["errors"]
    _assert_true(len(errs) > 0, "unknown operation name errors")
    print("[OK] test_named_operation passed")


# ── Tests: Type-level resolvers ─────────────────────────────────────


def test_type_resolver() raises:
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("fullName").to_py())
    _ = fields.append(FieldDef.int("age").to_py())
    schema.object_type("User", fields)
    var users_resolver = Python.evaluate(
        "lambda a,c: [{'fullName': {'first':'Ada','last':'Lovelace'}, 'age': 36}]"
    )
    schema.query("users", "[User]", users_resolver)
    var full_name_resolver = Python.evaluate(
        "lambda a, src: src['first'] + ' ' + src['last']"
    )
    schema.resolver("User", "fullName", full_name_resolver)

    var result = schema.execute("{ users { fullName age } }", Python.dict())
    var data = result["data"]
    var users = data["users"]
    _assert_equal_str(
        String(users[0]["fullName"]), "Ada Lovelace", "type resolver applied"
    )
    _assert_equal_int(Int(py=Python.int(users[0]["age"])), 36, "plain field")
    print("[OK] test_type_resolver passed")


# ── Tests: Variables and directives ─────────────────────────────────


def _demo_schema() raises -> GraphQLSchema:
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.id("id").to_py())
    _ = fields.append(FieldDef.string("name").to_py())
    _ = fields.append(FieldDef.int("age").to_py())
    schema.object_type("User", fields)
    var users_resolver = Python.evaluate(
        "lambda a,c: [{'id': i, 'name': 'N' + str(a.get('id', i)), 'age': 20 + i}"
        " for i in (range(a['id'], a['id'] + 2) if 'id' in a else range(1, 3))]"
    )
    schema.query("users", "[User]", users_resolver)
    return schema


def test_variables_and_directives() raises:
    var schema = _demo_schema()

    # $id reaches the resolver; @include(if: $withName) keeps the field.
    var ctx = Python.dict()
    var variables = Python.evaluate("lambda: {'id': 5, 'withName': True}")()
    _ = ctx.__setitem__("variables", value=variables)
    var doc = (
        "query ($id: Int, $withName: Boolean!) "
        "{ users(id: $id) @include(if: $withName) { name } }"
    )
    var result = schema.execute(doc, ctx)
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "no errors with variables")
    var data = result["data"]
    var users = data["users"]
    _assert_equal_int(len(users), 2, "two users for id=5")
    _assert_equal_str(String(users[0]["name"]), "N5", "variable reached resolver")

    # @skip(if: $withName) with a true variable drops the field.
    var ctx2 = Python.dict()
    _ = ctx2.__setitem__(
        "variables", value=Python.evaluate("lambda: {'id': 1, 'withName': True}")()
    )
    var doc2 = (
        "query ($id: Int, $withName: Boolean!) "
        "{ users(id: $id) @skip(if: $withName) { name } }"
    )
    var result2 = schema.execute(doc2, ctx2)
    var errors2 = result2["errors"]
    _assert_equal_int(len(errors2), 0, "no errors on skip")
    var has_users = Int(py=Python.int(
        Python.evaluate("lambda d: int('users' in d)")(result2["data"])
    ))
    _assert_true(has_users == 0, "@skip(true) drops the field")
    print("[OK] test_variables_and_directives passed")


def test_directives_on_fields() raises:
    var schema = _demo_schema()

    # @skip removes one field, siblings stay.
    var doc = "query Q($w: Boolean!) { users { id @skip(if: $w) name } }"
    var ctx = Python.dict()
    _ = ctx.__setitem__(
        "variables", value=Python.evaluate("lambda: {'w': True}")()
    )
    var result = schema.execute(doc, ctx)
    var users = result["data"]["users"]
    _assert_equal_str(String(users[0]["name"]), "N1", "name kept")
    var has_id = Int(py=Python.int(
        Python.evaluate("lambda u: int('id' in u)")(users[0])
    ))
    _assert_true(has_id == 0, "@skip(true) removes id")

    # @include(if: false) removes the field too.
    var doc2 = "query Q($w: Boolean!) { users { id @include(if: $w) name } }"
    var ctx2 = Python.dict()
    _ = ctx2.__setitem__(
        "variables", value=Python.evaluate("lambda: {'w': False}")()
    )
    var result2 = schema.execute(doc2, ctx2)
    var users2 = result2["data"]["users"]
    var has_id2 = Int(py=Python.int(
        Python.evaluate("lambda u: int('id' in u)")(users2[0])
    ))
    _assert_true(has_id2 == 0, "@include(false) removes id")
    print("[OK] test_directives_on_fields passed")


# ── Tests: Fragments ────────────────────────────────────────────────


def test_fragment_spread() raises:
    var schema = _demo_schema()

    # Named fragment defined after the operation.
    var doc = (
        "query Q { users { ...U } } "
        "fragment U on User { name }"
    )
    var result = schema.execute(doc, Python.dict())
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "fragment spread runs clean")
    var users = result["data"]["users"]
    _assert_equal_int(len(users), 2, "two users")
    _assert_equal_str(String(users[0]["name"]), "N1", "fragment field applied")
    var has_id = Int(py=Python.int(
        Python.evaluate("lambda u: int('id' in u)")(users[0])
    ))
    _assert_true(has_id == 0, "fields outside fragment not leaked")
    print("[OK] test_fragment_spread passed")


def test_inline_fragment() raises:
    var schema = _demo_schema()
    var doc = "{ users { ... on User { name } } }"
    var result = schema.execute(doc, Python.dict())
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "inline fragment runs clean")
    var users = result["data"]["users"]
    _assert_equal_str(String(users[0]["name"]), "N1", "inline fragment applied")
    print("[OK] test_inline_fragment passed")


def test_fragment_level_directive() raises:
    var schema = _demo_schema()

    # @skip on the spread drops the whole fragment.
    var doc = (
        "query Q($w: Boolean!) { users { ...U @skip(if: $w) name } } "
        "fragment U on User { age }"
    )
    var ctx = Python.dict()
    _ = ctx.__setitem__(
        "variables", value=Python.evaluate("lambda: {'w': True}")()
    )
    var result = schema.execute(doc, ctx)
    var users = result["data"]["users"]
    _assert_equal_str(String(users[0]["name"]), "N1", "sibling field kept")
    var has_age = Int(py=Python.int(
        Python.evaluate("lambda u: int('age' in u)")(users[0])
    ))
    _assert_true(has_age == 0, "@skip(true) drops fragment fields")

    # With the directive off, fragment fields appear.
    var ctx2 = Python.dict()
    _ = ctx2.__setitem__(
        "variables", value=Python.evaluate("lambda: {'w': False}")()
    )
    var result2 = schema.execute(doc, ctx2)
    var users2 = result2["data"]["users"]
    _assert_equal_str(String(users2[0]["age"]), "21", "fragment field present")
    print("[OK] test_fragment_level_directive passed")


# ── Tests: Nested field arguments ───────────────────────────────────


def test_nested_args_to_type_resolver() raises:
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("fullName").to_py())
    _ = fields.append(FieldDef.int("age").to_py())
    schema.object_type("User", fields)
    var users_resolver = Python.evaluate(
        "lambda a,c: [{'fullName': {'first': 'Ada', 'last': 'Lovelace'},"
        " 'age': 36}]"
    )
    schema.query("users", "[User]", users_resolver)
    var full_name_resolver = Python.evaluate(
        "lambda a, src: src['first'] + ' ' + src['last'] + '-' + str(a.get('n', 0))"
    )
    schema.resolver("User", "fullName", full_name_resolver)

    var result = schema.execute(
        "{ users { fullName(n: 2) age } }", Python.dict()
    )
    var data = result["data"]
    var users = data["users"]
    _assert_equal_str(
        String(users[0]["fullName"]),
        "Ada Lovelace-2",
        "nested field args reach the type resolver",
    )
    print("[OK] test_nested_args_to_type_resolver passed")


# ── Tests: SDL + introspection with mutations ───────────────────────


def test_sdl_mutation() raises:
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("name").to_py())
    schema.object_type("User", fields)
    var create_resolver = Python.evaluate("lambda a,c: {'name': 'x'}")
    schema.mutation("createUser", "User", create_resolver)

    var sdl = schema.to_sdl()
    var has_mut = Int(py=Python.int(
        Python.evaluate("lambda s: int('type Mutation' in s)")(PythonObject(sdl))
    ))
    _assert_true(has_mut != 0, "SDL contains Mutation")
    var has_root = Int(py=Python.int(
        Python.evaluate(
            "lambda s: int('mutation: Mutation' in s)")(PythonObject(sdl))
    ))
    _assert_true(has_root != 0, "SDL schema has mutation entry")
    print("[OK] test_sdl_mutation passed")


def test_introspection_mutation_type() raises:
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("name").to_py())
    schema.object_type("User", fields)
    var create_resolver = Python.evaluate("lambda a,c: {'name': 'x'}")
    schema.mutation("createUser", "User", create_resolver)

    var result = schema.execute("{ __schema }", Python.dict())
    var data = result["data"]
    var intro = data["__schema"]
    var mut_type = intro["mutationType"]
    _assert_true(not _is_none(mut_type), "mutationType present")
    var mfields = mut_type["fields"]
    _assert_true(len(mfields) > 0, "mutation fields listed")
    print("[OK] test_introspection_mutation_type passed")


# ═══════════════════════════════════════════════════════════════════
# Type-condition filtering + schema validation + custom directives
# ═══════════════════════════════════════════════════════════════════


def _nested_schema() raises -> GraphQLSchema:
    """User(id/name/age) + Post(title) with a list resolver."""
    var schema = GraphQLSchema("demo")
    var user_fields = Python.list()
    _ = user_fields.append(FieldDef.id("id").to_py())
    _ = user_fields.append(FieldDef.string("name").to_py())
    _ = user_fields.append(FieldDef.int("age").to_py())
    schema.object_type("User", user_fields)
    var post_fields = Python.list()
    _ = post_fields.append(FieldDef.string("title").to_py())
    schema.object_type("Post", post_fields)
    var users_resolver = Python.evaluate(
        "lambda a,c: [{'id': 1, 'name': 'Alice', 'age': 30}]"
    )
    schema.query("users", "[User]", users_resolver)
    return schema


def test_inline_type_condition_mismatch() raises:
    var schema = _nested_schema()
    var result = schema.execute(
        "{ users { ... on Post { title } name } }", Python.dict()
    )
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "mismatched inline condition is not an error")
    var users = result["data"]["users"]
    var u0 = users[0]
    _assert_equal_str(String(u0["name"]), "Alice", "matching field kept")
    _assert_true(_is_none(Python.evaluate("lambda d: d.get('title')")(u0)),
                 "mismatched inline group dropped")
    print("[OK] test_inline_type_condition_mismatch passed")


def test_named_fragment_type_mismatch() raises:
    var schema = _nested_schema()
    var doc = (
        "{ users { ...P name } } "
        "fragment P on Post { title }"
    )
    var result = schema.execute(doc, Python.dict())
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "mismatched fragment is not an error")
    var u0 = result["data"]["users"][0]
    _assert_equal_str(String(u0["name"]), "Alice", "matching field kept")
    _assert_true(_is_none(Python.evaluate("lambda d: d.get('title')")(u0)),
                 "mismatched fragment group dropped")
    print("[OK] test_named_fragment_type_mismatch passed")


def test_unknown_nested_field_validation() raises:
    var schema = _nested_schema()
    var result = schema.execute("{ users { name nope } }", Python.dict())
    var errors = result["errors"]
    _assert_true(len(errors) > 0, "unknown nested field is a validation error")
    _assert_true(
        String(errors[0]["message"]).find("Unknown field: nope") != -1,
        "message names field",
    )
    _assert_true(_is_none(result["data"]), "validation error nulls data")
    print("[OK] test_unknown_nested_field_validation passed")


# ── Tests: resolver contract + error shape (V2-14) ────────────────


def test_resolver_returns_json_string() raises:
    """A resolver may hand back its data as a JSON document in a String.

    That is the contract since V2-14: the string is parsed straight
    into the value the envelope carries, so resolver data is never
    serialized by Python on its way to the wire.  Python objects (what
    the rest of this file's resolvers return) are still accepted — the
    1.x shape, converted once through Python's ``json.dumps``.
    """
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("name").to_py())
    _ = fields.append(FieldDef.int("age").to_py())
    schema.object_type("User", fields)
    schema.query(
        "users",
        "[User]",
        Python.evaluate("lambda a, c: '[{\"name\": \"Ada\", \"age\": 36}]'"),
    )
    schema.query("count", "Int", Python.evaluate("lambda a, c: '42'"))
    # A String that is not a JSON document is the string value itself:
    # the shape every 1.x resolver used for a scalar.
    schema.query("greeting", "String", Python.evaluate("lambda a, c: 'hello'"))

    var result = schema.execute(
        "{ users { name age } count greeting }", Python.dict()
    )
    var data = result["data"]
    _assert_equal_str(
        String(data["users"][0]["name"]), "Ada", "an object layer from a String"
    )
    _assert_equal_int(
        Int(py=Python.int(data["users"][0]["age"])), 36, "a nested int"
    )
    _assert_equal_int(
        Int(py=Python.int(data["count"])), 42, "a document that is a number"
    )
    _assert_equal_str(
        String(data["greeting"]), "hello", "a bare string is a string value"
    )
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "no errors on the String path")
    print("[OK] test_resolver_returns_json_string passed")


def test_error_elements_are_objects() raises:
    """Every error element is ``{"message": ...}`` (+ ``path`` when known).

    Until V2-14 the schema path appended bare strings, the http-level
    400s carried ``{"message": ...}``, and the SSE error frame carried
    an object again — three shapes for one concept, and the docs showed
    the string one.  This pins the object, and the path a field-level
    failure reports.
    """
    var schema = _nested_schema()
    var result = schema.execute("{ users { name nope } }", Python.dict())
    var errors = result["errors"]
    _assert_true(len(errors) > 0, "unknown field is reported")
    var first = errors[0]
    _assert_true(
        String(first["message"]).find("Unknown field: nope") != -1,
        "validation error carries its message",
    )

    var missing = schema.execute("{ nosuchfield }", Python.dict())
    var root_err = missing["errors"][0]
    _assert_true(
        String(root_err["message"]).find("Unknown field: nosuchfield") != -1,
        "a root-level failure too",
    )

    # A field the engine *ran* (rather than rejected up front) reports
    # where it failed.
    var boom_schema = GraphQLSchema("demo")
    boom_schema.query("boom", "String", Python.evaluate("lambda a, c: 1/0"))
    var boom = boom_schema.execute("{ boom }", Python.dict())
    var be = boom["errors"][0]
    _assert_true(
        String(be["message"]).find("Resolver error for field: boom") != -1,
        "a raising resolver is reported, not thrown",
    )
    _assert_equal_str(String(be["path"][0]), "boom", "the failing field's path")
    print("[OK] test_error_elements_are_objects passed")


def test_execute_document_returns_value() raises:
    """``execute_document`` is the execution path; ``execute`` adapts it.

    The engine's own result is a ``json.Value``; the Python dict that
    ``execute`` hands back is rendered from that one document, so the
    two cannot disagree.
    """
    var schema = _nested_schema()
    var envelope = schema.execute_document("{ users { name } }", "", Python.dict())
    var rendered = dumps(envelope)
    _assert_true(
        rendered.find("Alice") != -1, "value carries the resolver's data: "
        + rendered,
    )
    _assert_true(
        rendered.find('"errors":[]') != -1, "and its (empty) errors: "
        + rendered,
    )
    var via_python = schema.execute("{ users { name } }", Python.dict())
    _assert_equal_str(
        String(via_python["data"]["users"][0]["name"]), "Alice",
        "the Python adapter agrees",
    )
    print("[OK] test_execute_document_returns_value passed")


def test_scalar_subselection_validation() raises:
    var schema = _nested_schema()
    var result = schema.execute("{ users { age { x } } }", Python.dict())
    var errors = result["errors"]
    _assert_true(len(errors) > 0, "scalar sub-selection is a validation error")
    _assert_true(
        String(errors[0]).find("cannot have sub-selections") != -1,
        "message explains sub-selections",
    )
    print("[OK] test_scalar_subselection_validation passed")


def test_unknown_fragment_validation() raises:
    var schema = _nested_schema()
    var r1 = schema.execute("{ users { ...Missing } }", Python.dict())
    var e1 = r1["errors"]
    _assert_true(len(e1) > 0, "undefined fragment is a validation error")
    _assert_true(
        String(e1[0]).find("Unknown fragment: Missing") != -1, "message names fragment"
    )
    var r2 = schema.execute("{ users { ... on Nope { x } } }", Python.dict())
    var e2 = r2["errors"]
    _assert_true(len(e2) > 0, "unknown inline type is a validation error")
    _assert_true(
        String(e2[0]).find("Unknown fragment type: Nope") != -1,
        "message names type",
    )
    print("[OK] test_unknown_fragment_validation passed")


def test_unknown_directive_validation() raises:
    var schema = _nested_schema()
    var result = schema.execute("{ users @secret { name } }", Python.dict())
    var errors = result["errors"]
    _assert_true(len(errors) > 0, "unregistered directive is a validation error")
    _assert_true(
        String(errors[0]).find("Unknown directive: @secret") != -1,
        "message names directive",
    )
    print("[OK] test_unknown_directive_validation passed")


def test_directive_wrong_location() raises:
    var schema = _nested_schema()
    var locs = Python.list()
    _ = locs.append("FIELD")
    var handler = Python.evaluate("lambda a, c: True")
    schema.directive("owner", locs, handler)
    var result = schema.execute(
        "{ users { ... on User @owner { name } } }", Python.dict()
    )
    var errors = result["errors"]
    _assert_true(len(errors) > 0, "misplaced directive is a validation error")
    _assert_true(
        String(errors[0]).find("not allowed on 'INLINE_FRAGMENT'") != -1,
        "message names offending location",
    )
    print("[OK] test_directive_wrong_location passed")


def test_custom_directive_field() raises:
    var schema = _nested_schema()
    var locs = Python.list()
    _ = locs.append("FIELD")
    var handler = Python.evaluate(
        "lambda args, ctx: args.get('role') != ctx.get('role')"
    )
    schema.directive("auth", locs, handler)
    var ctx = Python.dict()
    _ = ctx.__setitem__("role", value=PythonObject("user"))

    var keep = schema.execute(
        '{ users @auth(role: "user") { name } }', ctx
    )
    var keep_errors = keep["errors"]
    _assert_equal_int(len(keep_errors), 0, "authorized field runs")
    _assert_equal_str(
        String(keep["data"]["users"][0]["name"]), "Alice", "field kept"
    )

    var drop = schema.execute(
        '{ users @auth(role: "admin") { name } }', ctx
    )
    var drop_errors = drop["errors"]
    _assert_equal_int(len(drop_errors), 0, "denied field is not an error")
    _assert_true(
        _is_none(Python.evaluate("lambda d: d.get('users')")(drop["data"])),
        "field dropped by custom directive",
    )
    print("[OK] test_custom_directive_field passed")


def test_custom_directive_inline_fragment() raises:
    var schema = _nested_schema()
    # Empty location list allows the directive anywhere.
    var locs = Python.evaluate("lambda: []")()
    var handler = Python.evaluate(
        "lambda args, ctx: args.get('role') != ctx.get('role')"
    )
    schema.directive("auth", locs, handler)
    var ctx = Python.dict()
    _ = ctx.__setitem__("role", value=PythonObject("user"))

    var result = schema.execute(
        '{ users { ... on User @auth(role: "admin") { name } age } }', ctx
    )
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "fragment directive runs clean")
    var u0 = result["data"]["users"][0]
    _assert_true(
        _is_none(Python.evaluate("lambda d: d.get('name')")(u0)),
        "directive on fragment gates the whole group",
    )
    _assert_equal_int(Int(py=Python.int(u0["age"])), 30, "sibling field kept")
    print("[OK] test_custom_directive_inline_fragment passed")


def test_directive_missing_if_and_raising_handler() raises:
    """Missing-if coercion, raising custom handlers, resolved args.

    ``@skip(if: true)`` / ``@include(if: false)`` were covered; the
    coercion of a MISSING ``if`` argument was not: the docstring promises
    it is treated as falsey, so ``@include`` with no ``if`` drops the
    node while ``@skip`` with no ``if`` keeps it.  A custom handler that
    RAISES must keep its node ("directive errors do not abort a query")
    — the except branch had no witness.  And a custom directive's args
    must arrive variable-resolved.
    """
    var schema = _nested_schema()

    # 1. @skip(if: false) keeps the field — only skip(true) was covered.
    var ctx = Python.dict()
    _ = ctx.__setitem__(
        "variables", value=Python.evaluate("lambda: {'w': False}")()
    )
    var r = schema.execute(
        "query Q($w: Boolean!) { users { id @skip(if: $w) name } }", ctx
    )
    _assert_equal_int(len(r["errors"]), 0, "skip(false) is not an error")
    var has_id = Int(py=Python.int(
        Python.evaluate("lambda u: int('id' in u)")(r["data"]["users"][0])
    ))
    _assert_true(has_id == 1, "@skip(false) keeps the field")

    # 2. A MISSING if is falsey: @include with no if drops the node.
    var r2 = schema.execute("{ users @include { name } }", Python.dict())
    _assert_true(
        _is_none(Python.evaluate("lambda d: d.get('users')")(r2["data"])),
        "@include without if must drop the field",
    )

    # 3. ... and @skip with no if keeps it.
    var r3 = schema.execute("{ users @skip { name } }", Python.dict())
    _assert_equal_int(len(r3["errors"]), 0, "@skip without if is clean")
    _assert_equal_str(
        String(r3["data"]["users"][0]["name"]),
        "Alice",
        "@skip without if keeps the field",
    )

    # 4. A raising custom handler keeps its node and reports no error.
    var schema2 = _nested_schema()
    var locs = Python.evaluate("lambda: []")()
    var boom = Python.evaluate(
        "lambda a, c: (_ for _ in ()).throw(RuntimeError('boom'))"
    )
    schema2.directive("boom", locs, boom)
    var r4 = schema2.execute("{ users @boom { name } }", Python.dict())
    _assert_equal_int(len(r4["errors"]), 0, "a raising handler is not an error")
    _assert_equal_str(
        String(r4["data"]["users"][0]["name"]),
        "Alice",
        "the raising handler keeps its node",
    )

    # 5. Custom directive args arrive variable-resolved: $r controls it.
    var schema3 = _nested_schema()
    var locs3 = Python.evaluate("lambda: []")()
    var handler = Python.evaluate(
        "lambda a, c: a.get('role') != c.get('role')"
    )
    schema3.directive("auth", locs3, handler)
    var ctx5 = Python.dict()
    _ = ctx5.__setitem__("role", value=PythonObject("user"))
    _ = ctx5.__setitem__(
        "variables", value=Python.evaluate("lambda: {'r': 'user'}")()
    )
    var r5 = schema3.execute(
        "query Q($r: String) { users @auth(role: $r) { name } }", ctx5
    )
    _assert_equal_str(
        String(r5["data"]["users"][0]["name"]),
        "Alice",
        "a variable-resolved matching role keeps the field",
    )
    _ = ctx5.__setitem__(
        "variables", value=Python.evaluate("lambda: {'r': 'admin'}")()
    )
    var r6 = schema3.execute(
        "query Q($r: String) { users @auth(role: $r) { name } }", ctx5
    )
    _assert_true(
        _is_none(Python.evaluate("lambda d: d.get('users')")(r6["data"])),
        "a variable-resolved mismatching role drops the field",
    )
    print("[OK] test_directive_missing_if_and_raising_handler passed")


# ── Tests: Two-phase batch loaders (DataLoader) ──────────────────────


def _user_post_schema() raises -> GraphQLSchema:
    """User(id/name/posts) + Post(title); users resolver returns id-less rows."""
    var schema = GraphQLSchema("demo")
    var post_fields = Python.list()
    _ = post_fields.append(FieldDef.string("title").to_py())
    schema.object_type("Post", post_fields)
    var user_fields = Python.list()
    _ = user_fields.append(FieldDef.id("id").to_py())
    _ = user_fields.append(FieldDef.string("name").to_py())
    var posts_field = FieldDef("posts", "Post")
    posts_field.list_type()
    _ = user_fields.append(posts_field.to_py())
    schema.object_type("User", user_fields)
    var users_resolver = Python.evaluate(
        "lambda a,c: [{'id': 1, 'name': 'Alice'}, {'id': 2, 'name': 'Bob'}]"
    )
    schema.query("users", "[User]", users_resolver)
    return schema


def _counting_posts_loader() raises -> Tuple[PythonObject, PythonObject]:
    """Return (counter_dict, loader); loader counts calls and key set."""
    var counter = Python.evaluate("lambda: {'calls': 0, 'keys': []}")()
    var loader = Python.evaluate(
        "lambda st: (lambda keys, ctx: "
        "st.__setitem__('calls', st['calls'] + 1) or "
        "st.__setitem__('keys', st['keys'] + list(keys)) or "
        "{k: [{'title': 'T' + str(k) + '-' + str(i)} for i in range(2)] "
        "for k in keys})"
    )(counter)
    return counter, loader


def test_batch_loader_list_n1() raises:
    var schema = _user_post_schema()
    var pair = _counting_posts_loader()
    var counter = pair[0]
    var loader = pair[1]
    schema.batch_loader("User", "posts", "id", loader)

    var result = schema.execute(
        "{ users { id name posts { title } } }", Python.dict()
    )
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "batch loader runs clean")
    var users = result["data"]["users"]
    _assert_equal_int(
        Int(py=Python.int(counter["calls"])), 1, "one loader call for the layer"
    )
    var p0 = users[0]["posts"]
    _assert_equal_int(len(p0), 2, "user 1 posts loaded")
    _assert_equal_str(String(p0[0]["title"]), "T1-0", "nested selection filtered")
    var p1 = users[1]["posts"]
    _assert_equal_int(len(p1), 2, "user 2 posts loaded")
    _assert_equal_str(String(p1[1]["title"]), "T2-1", "user 2 post title")
    print("[OK] test_batch_loader_list_n1 passed")


def test_batch_loader_dedup_and_missing_keys() raises:
    var schema = _user_post_schema()
    var pair = _counting_posts_loader()
    var counter = pair[0]
    var loader = pair[1]
    schema.batch_loader("User", "posts", "id", loader)
    # Second user row repeats id=1 to prove key dedup across the layer.
    var users_resolver = Python.evaluate(
        "lambda a,c: [{'id': 1, 'name': 'A'}, {'id': 1, 'name': 'A2'}, "
        "{'id': 2, 'name': 'B'}]"
    )
    schema.query("users", "[User]", users_resolver)

    var result = schema.execute("{ users { name posts { title } } }", Python.dict())
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "dedup layer runs clean")
    var keys = counter["keys"]
    _assert_equal_int(len(keys), 2, "deduplicated key list has two entries")
    _assert_equal_int(Int(py=Python.int(keys[0])), 1, "first key")
    _assert_equal_int(Int(py=Python.int(keys[1])), 2, "second key")
    _assert_equal_int(
        Int(py=Python.int(counter["calls"])), 1, "still a single loader call"
    )
    var users = result["data"]["users"]
    _assert_equal_int(len(users[1]["posts"]), 2, "duplicate-key parent also filled")
    print("[OK] test_batch_loader_dedup_and_missing_keys passed")


def test_batch_loader_single_object() raises:
    var schema = GraphQLSchema("demo")
    var post_fields = Python.list()
    _ = post_fields.append(FieldDef.string("title").to_py())
    schema.object_type("Post", post_fields)
    var user_fields = Python.list()
    _ = user_fields.append(FieldDef.id("id").to_py())
    var posts_field = FieldDef("posts", "Post")
    posts_field.list_type()
    _ = user_fields.append(posts_field.to_py())
    schema.object_type("User", user_fields)
    var user_resolver = Python.evaluate(
        "lambda a,c: {'id': a.get('id', 7)}"
    )
    schema.query("user", "User", user_resolver)
    var pair = _counting_posts_loader()
    var counter = pair[0]
    var loader = pair[1]
    schema.batch_loader("User", "posts", "id", loader)

    var result = schema.execute("{ user(id: 3) { id posts { title } } }", Python.dict())
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "single-object batch runs clean")
    _assert_equal_int(
        Int(py=Python.int(counter["calls"])), 1, "single parent triggers one call"
    )
    var u = result["data"]["user"]
    _assert_equal_int(len(u["posts"]), 2, "single object posts loaded")
    _assert_equal_str(String(u["posts"][0]["title"]), "T3-0", "key from id field")
    print("[OK] test_batch_loader_single_object passed")


def test_batch_loader_keeps_present_field() raises:
    """A parent that already carries the field is not sent to the loader."""
    var schema = _user_post_schema()
    var pair = _counting_posts_loader()
    var counter = pair[0]
    var loader = pair[1]
    schema.batch_loader("User", "posts", "id", loader)
    var users_resolver = Python.evaluate(
        "lambda a,c: [{'id': 1, 'name': 'A', "
        "'posts': [{'title': 'inline'}]}]"
    )
    schema.query("users", "[User]", users_resolver)

    var result = schema.execute("{ users { name posts { title } } }", Python.dict())
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "present field runs clean")
    _assert_equal_int(
        Int(py=Python.int(counter["calls"])), 0, "loader not called when field present"
    )
    var u0 = result["data"]["users"][0]
    _assert_equal_str(
        String(u0["posts"][0]["title"]), "inline", "inline value kept"
    )
    print("[OK] test_batch_loader_keeps_present_field passed")


def test_batch_loader_raising_is_dropped() raises:
    var schema = _user_post_schema()
    var loader = Python.evaluate("lambda keys, ctx: (_ for _ in ()).throw(Exception('boom'))")
    schema.batch_loader("User", "posts", "id", loader)

    var result = schema.execute("{ users { id posts { title } } }", Python.dict())
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "raising loader is not an execution error")
    var users = result["data"]["users"]
    _assert_true(
        _is_none(Python.evaluate("lambda d: d.get('posts')")(users[0])),
        "failed batch drops the field per parent",
    )
    print("[OK] test_batch_loader_raising_is_dropped passed")


def test_batch_loader_missing_key_value() raises:
    var schema = _user_post_schema()
    var loader = Python.evaluate(
        "lambda keys, ctx: {k: [{'title': 'only'}] for k in keys if k == 1}"
    )
    schema.batch_loader("User", "posts", "id", loader)

    var result = schema.execute("{ users { id posts { title } } }", Python.dict())
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "partial loader result runs clean")
    var users = result["data"]["users"]
    _assert_equal_int(len(users[0]["posts"]), 1, "covered key resolved")
    _assert_true(
        _is_none(Python.evaluate("lambda d: d.get('posts')")(users[1])),
        "uncovered key leaves field absent",
    )
    print("[OK] test_batch_loader_missing_key_value passed")


def _expect_tokenize_error(query: String, message: String, depth: Int = 4) raises:
    var rejected = False
    try:
        _ = _tokenize(query, GraphQLLimits(max_depth=depth))
    except err:
        rejected = True
        _assert_true(String(err).find(message) != -1, "expected tokenizer error: " + String(err))
    _assert_true(rejected, "tokenizer must reject: " + query)


def test_tokenizer_delimiter_budget() raises:
    var bypass = "{"
    for _ in range(8):
        bypass += ") field {"
    bypass += "leaf"
    for _ in range(9):
        bypass += "}"
    _expect_tokenize_error(bypass, "GraphQL mismatched delimiter")
    var malformed: List[String] = ["{]", "[)", "(}", "([)]", ")", "]", "}"]
    for query in malformed:
        _expect_tokenize_error(query, "GraphQL mismatched delimiter")
    var unfinished: List[String] = ["{ field", "[1", "(x: 1", "{ field(x: [1])"]
    for query in unfinished:
        _expect_tokenize_error(query, "GraphQL unclosed delimiter")
    _ = _tokenize("{ field(x: [{v: 1}]) }", GraphQLLimits(max_depth=4))
    _expect_tokenize_error("{ field(x: [{v: 1}]) }", "GraphQL parse depth budget exceeded", 3)
    _ = _tokenize("{ a { b { c { leaf } } } }", GraphQLLimits(max_depth=4))
    _expect_tokenize_error("{ a { b { c { d { leaf } } } } }", "GraphQL parse depth budget exceeded")
    _ = _tokenize("{ a { leaf } b { leaf } }", GraphQLLimits(max_depth=2))
    _ = _tokenize('{ field(x: ")}][({") }', GraphQLLimits(max_depth=2))
    print("[OK] test_tokenizer_delimiter_budget passed")


def _budget_schema(name: String, limits: GraphQLLimits) raises -> GraphQLSchema:
    """User list schema carrying *limits* — two users, three selectable fields."""
    var schema = GraphQLSchema(name, limits)
    var fields = Python.list()
    _ = fields.append(FieldDef.id("id").to_py())
    _ = fields.append(FieldDef.string("name").to_py())
    _ = fields.append(FieldDef.int("age").to_py())
    schema.object_type("User", fields)
    var users_resolver = Python.evaluate(
        "lambda a,c: [{'id': i, 'name': 'N' + str(i), 'age': 20 + i}"
        " for i in (1, 2)]"
    )
    schema.query("users", "[User]", users_resolver)
    return schema


def test_execution_budget() raises:
    # 1. Expanded nodes are charged while the selection tree is expanded —
    #    `{ users { id name age } }` is four nodes — so the limit is what
    #    stops a fragment graph from expanding without bound, and it stops
    #    it before any resolver runs.
    var tight = _budget_schema("tight", GraphQLLimits(max_expanded_nodes=3))
    var raised = ""
    try:
        _ = tight.execute("{ users { id name age } }", Python.dict())
    except e:
        raised = String(e)
    _assert_true(
        raised.find("GraphQL expanded node budget exceeded") >= 0,
        "expansion over the node budget is rejected (got: " + raised + ")",
    )

    var roomy = _budget_schema("roomy", GraphQLLimits(max_expanded_nodes=5))
    var ok = roomy.execute("{ users { id name age } }", Python.dict())
    _assert_equal_int(len(ok["errors"]), 0, "within the node budget it runs")

    # Fragments expand before they are charged too: a spread is not a way
    # around the budget.
    var frag = _budget_schema("frag", GraphQLLimits(max_expanded_nodes=3))
    var frag_raised = ""
    try:
        _ = frag.execute(
            "{ users { ...U } } fragment U on User { id name age }",
            Python.dict(),
        )
    except e:
        frag_raised = String(e)
    _assert_true(
        frag_raised.find("GraphQL expanded node budget exceeded") >= 0,
        "fragment expansion is metered (got: " + frag_raised + ")",
    )

    # 2. Resolver calls: one top-level resolver plus one type resolver per
    #    user (two users) is three invocations.
    var calls = _budget_schema("calls", GraphQLLimits(max_resolver_calls=2))
    var name_resolver = Python.evaluate("lambda a, src: str(src).upper()")
    calls.resolver("User", "name", name_resolver)
    var call_raised = ""
    try:
        _ = calls.execute("{ users { id name } }", Python.dict())
    except e:
        call_raised = String(e)
    _assert_true(
        call_raised.find("GraphQL resolver call budget exceeded") >= 0,
        "resolver calls over the budget are rejected"
        + " (got: " + call_raised + ")",
    )

    var calls_ok = _budget_schema("calls-ok", GraphQLLimits())
    calls_ok.resolver("User", "name", name_resolver)
    var ok_result = calls_ok.execute("{ users { id name } }", Python.dict())
    _assert_equal_int(
        len(ok_result["errors"]), 0, "within the call budget it runs"
    )
    print("[OK] test_execution_budget passed")




def test_alias_is_the_response_key() raises:
    # Alias support: `{ a: hello }` must select the schema field
    # `hello` and land its data under the key `a` -- the parser
    # previously read the alias as the field name.
    var schema = GraphQLSchema("alias-test")
    var r = Python.evaluate("lambda args, ctx: '{\"x\": \"world\"}'")
    schema.query("hello", "String", r)
    var result = schema.execute("{ a: hello b: hello }", Python.dict())
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "aliased fields execute")
    var data = result["data"]
    _assert_true(data.__contains__("a"), "first alias is the response key")
    _assert_true(data.__contains__("b"), "second alias is the response key")
    _assert_true(not data.__contains__("hello"), "aliased field must not appear under its own name")
    var f = Python.evaluate("lambda d: d['data']['a']['x'] == 'world' and d['data']['b']['x'] == 'world'")
    _assert_true(Int(py=f(result)) == 1, "both aliases carry the resolver data")
    print("[OK] test_alias_is_the_response_key passed")


def test_fragment_on_root_type() raises:
    # `... on Query` is legal GraphQL: the roots exist implicitly
    # (query()/mutation() attach fields without object_type calls).
    var schema = GraphQLSchema("frag-root")
    var r = Python.evaluate("lambda args, ctx: '{\"x\": 1}'")
    schema.query("hello", "String", r)
    var result = schema.execute(
        "fragment F on Query { hello }" + chr(10) + "query { ...F }",
        Python.dict(),
    )
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "root-conditioned fragment expands")
    var f = Python.evaluate("lambda d: d['data']['hello']['x']")
    _assert_equal_str(String(f(result)), "1", "fragment field lands in data")
    print("[OK] test_fragment_on_root_type passed")


def test_depth_budget_refuses_deep_documents() raises:
    var schema = GraphQLSchema("shallow", GraphQLLimits(max_depth=2))
    var r = Python.evaluate("lambda args, ctx: '{}'")
    schema.query("hello", "Deep", r)
    var raised = False
    try:
        var _ = schema.execute("{ hello { hello { hello { hello } } } }", Python.dict())
    except:
        raised = True
    _assert_true(raised, "depth beyond the budget is refused")
    var ok = schema.execute("{ hello }", Python.dict())
    var errors = ok["errors"]
    _assert_equal_int(len(errors), 0, "within-budget document still runs")
    print("[OK] test_depth_budget_refuses_deep_documents passed")


def test_state_roundtrip() raises:
    var schema = GraphQLSchema("roundtrip")
    var r = Python.evaluate("lambda args, ctx: '{\"x\": \"kept\"}'")
    schema.query("hello", "String", r)
    var revived = GraphQLSchema.from_state(schema.export_state())
    var result = revived.execute("{ hello }", Python.dict())
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "revived schema executes")
    var f = Python.evaluate("lambda d: d['data']['hello']['x']")
    _assert_equal_str(String(f(result)), "kept", "revived resolver still answers")
    print("[OK] test_state_roundtrip passed")


def test_limits_validate_rejects_nonpositive() raises:
    var ok = GraphQLLimits()
    ok.validate()  # defaults are positive
    var bad = GraphQLLimits(max_depth=0)
    var raised = False
    try:
        bad.validate()
    except:
        raised = True
    _assert_true(raised, "non-positive limit must be rejected")
    print("[OK] test_limits_validate_rejects_nonpositive passed")
def test_document_parser_shapes() raises:
    """Alias, variable marker, directives, and fragment shapes of the doc parser.

    The execution tests drive the parser through the schema, so the
    parser's own output shapes were only ever seen through two layers
    of rewriting: the alias (``a: hello`` must look up ``hello`` and
    answer under ``a``), the ``$var`` marker dict the executor
    substitutes later, directives attached both before and after a
    sub-selection, and the fragment list a spread targets.
    """
    var tokens = _tokenize(
        '{ a: hello(x: 1, f: 2.5, s: "hi", t: true, n: null, l: [1, 2])'
        ' @include(if: true) { sub } }',
        GraphQLLimits(),
    )
    var doc = _parse_document(tokens)
    var ops = doc["operations"]
    _assert_true(len(ops) == 1, "one operation, got " + String(len(ops)))
    var op = ops[0]
    _assert_true(String(op["type"]) == "query", "a bare selection defaults to query")
    var sel = op["selections"][0]
    _assert_true(String(sel["alias"]) == "a", "the alias is the response key")
    _assert_true(String(sel["field"]) == "hello", "the aliased field is hello")
    _assert_true(String(sel["args"]["x"]) == "1", "int arg")
    _assert_true(String(sel["args"]["f"]) == "2.5", "float arg")
    _assert_true(String(sel["args"]["s"]) == "hi", "string arg")
    _assert_true(String(sel["args"]["t"]) == "True", "bool arg")
    _assert_true(String(sel["args"]["n"]) == "None", "null arg")
    _assert_true(len(sel["args"]["l"]) == 2, "list arg length")
    _assert_true(len(sel["directives"]) == 1, "the directive is attached")
    _assert_true(
        String(sel["directives"][0]["name"]) == "include",
        "the directive keeps its name",
    )
    _assert_true(String(sel["directives"][0]["args"]["if"]) == "True", "and its args")
    _assert_true(len(sel["selections"]) == 1, "the sub-selection rides along")

    var vt = _tokenize("{ q(u: $id) }", GraphQLLimits())
    var vd = _parse_document(vt)
    var vsel = vd["operations"][0]["selections"][0]
    _assert_true(
        String(vsel["args"]["u"]["__nova_var__"]) == "id",
        "a $var becomes the marker dict the executor substitutes",
    )

    var ft = _tokenize("query Q { ...F } fragment F on T { x }", GraphQLLimits())
    var fd = _parse_document(ft)
    _assert_true(len(fd["fragments"]) == 1, "the fragment definition is listed")
    _assert_true(
        String(fd["fragments"][0]["name"]) == "F",
        "the fragment keeps its name",
    )
    _assert_true(
        String(fd["fragments"][0]["type"]) == "T",
        "with its type condition",
    )
    var spread = fd["operations"][0]["selections"][0]
    _assert_true(String(spread["spread"]) == "F", "the selection is a spread of F")
    _assert_true(
        String(fd["operations"][0]["type"]) == "query"
        and String(fd["operations"][0]["name"]) == "Q",
        "the named operation keeps its name",
    )

    var dt = _tokenize("{ f @x { c } @y }", GraphQLLimits())
    var dd = _parse_document(dt)
    var dsel = dd["operations"][0]["selections"][0]
    _assert_true(
        len(dsel["directives"]) == 2,
        "directives on both sides of the sub-selection merge",
    )
    _assert_true(
        String(dsel["directives"][0]["name"]) == "x",
        "the pre-sub-selection directive is first",
    )
    _assert_true(
        String(dsel["directives"][1]["name"]) == "y",
        "the trailing directive comes after",
    )

    var mt = _tokenize("mutation M { set }", GraphQLLimits())
    var md = _parse_document(mt)
    _assert_true(
        String(md["operations"][0]["type"]) == "mutation",
        "the mutation keyword sets the operation type",
    )
    _assert_true(
        String(md["operations"][0]["name"]) == "M",
        "and the mutation keeps its name",
    )




def _test_auto_graphql_waves() raises:
    """Witnesses for the graphql/parser.mojo auto-mutant classes.

    Sections: the three budgets (validate positivity, exactly-at-
    input-budget acceptance, token budget), the unterminated string
    that must fall through to the delimiter check, the whole
    backslash escape table pinned char by char, the negative number
    token, the end-of-tokens guards, the variable-definition skip,
    list and object VALUE equality (a length assert alone cannot
    see a comma that stops being consumed), the stray-directive
    recovery, and the no-progress guard that must advance.
    """
    # -- GraphQLLimits.validate positivity (89) --
    var raised = False
    try:
        _ = _tokenize("", GraphQLLimits(max_input_bytes=0))
    except err:
        raised = True
        _assert_true(
            String(err).find("must be positive") != -1,
            "zero input budget is rejected: " + String(err),
        )
    _assert_true(raised, "zero max_input_bytes must raise")

    # -- zero token budget is also rejected (89 #cmp2) --
    var raised_tok = False
    try:
        _ = _tokenize("{ a }", GraphQLLimits(max_tokens=0))
    except err:
        raised_tok = True
        _assert_true(
            String(err).find("must be positive") != -1,
            "zero token budget is rejected: " + String(err),
        )
    _assert_true(raised_tok, "zero max_tokens must raise")

    # -- exactly-at input budget accepted (98) --
    var one = _tokenize("a", GraphQLLimits(max_input_bytes=1))
    _assert_true(len(one) == 1, "input at the byte budget is accepted")

    # -- token budget (109) --
    var raised2 = False
    try:
        _ = _tokenize("a b", GraphQLLimits(max_tokens=1))
    except err:
        raised2 = True
        _assert_true(
            String(err).find("token budget") != -1,
            "token budget is rejected: " + String(err),
        )
    _assert_true(raised2, "two tokens under max_tokens=1 must raise")

    # -- unterminated string falls to the delimiter check (140) --
    _expect_tokenize_error("{ a(b: \"abc)", "GraphQL unclosed delimiter")

    # -- escape table, char by char (144..156) --
    var esc = _tokenize(
        "{ a(s: \"\\n\\t\\r\\\"\\'\\\\\\/x\") }",
        GraphQLLimits(),
    )
    _assert_true(String(esc[5][0]) == "STRING", "the escape string tokenizes")
    _assert_true(
        String(esc[5][1]) == "\n\t\r\"'\\/x",
        "every escape decodes to its char",
    )

    # -- negative number token (185/188) --
    var neg = _tokenize("{ a(x: -5) }", GraphQLLimits())
    _assert_true(String(neg[5][0]) == "INT", "the negative number is one INT")
    _assert_true(String(neg[5][1]) == "-5", "the minus rides in the token")

    # -- end-of-tokens kind guard (223) --
    var doc = _parse_document(_tokenize("{ a }", GraphQLLimits()))
    _assert_true(len(doc["operations"]) == 1, "the bare doc parses")
    _assert_true(
        String(doc["operations"][0]["selections"][0]["field"]) == "a",
        "its field survives the end-of-tokens walk",
    )

    # -- variable-definition skip (243/247) --
    var vd = _parse_document(
        _tokenize("query Q($v: Int) { a }", GraphQLLimits())
    )
    _assert_true(len(vd["operations"]) == 1, "the var-def doc parses")
    _assert_true(
        String(vd["operations"][0]["name"]) == "Q",
        "the operation name survives the skip",
    )
    _assert_true(
        String(vd["operations"][0]["selections"][0]["field"]) == "a",
        "and so does the selection",
    )

    # -- list values, not just length (283) --
    var lv = _parse_document(_tokenize("{ a(l: [1, 2]) }", GraphQLLimits()))
    var l = lv["operations"][0]["selections"][0]["args"]["l"]
    _assert_true(len(l) == 2, "two list items")
    _assert_true(String(l[0]) == "1", "first list item is 1")
    _assert_true(String(l[1]) == "2", "second list item is 2")

    # -- object values, key by key (292/295/299/301) --
    var ov = _parse_document(_tokenize("{ a(o: {k: 1, j: 2}) }", GraphQLLimits()))
    var o = ov["operations"][0]["selections"][0]["args"]["o"]
    _assert_true(len(o) == 2, "two object entries")
    _assert_true(String(o["k"]) == "1", "object entry k")
    _assert_true(String(o["j"]) == "2", "object entry j")

    # -- a consumed } must not eat the next selection (301) --
    var ov2 = _parse_document(
        _tokenize("{ a(o: {k: 1, j: 2}) b }", GraphQLLimits())
    )
    var sels2 = ov2["operations"][0]["selections"]
    _assert_true(len(sels2) == 2, "the object arg leaves room for field b")
    _assert_true(String(sels2[1]["field"]) == "b", "and b keeps its name")

    # -- stray directive recovery (401/403) --
    var sv = _parse_document(_tokenize("{ @x(a: 1) b }", GraphQLLimits()))
    var svs = sv["operations"][0]["selections"]
    _assert_true(len(svs) == 1, "the stray directive leaves one selection")
    _assert_true(String(svs[0]["field"]) == "b", "and it is field b")

    # -- the no-progress guard must advance (538) --
    var gj = _parse_document(_tokenize("{ a } ,", GraphQLLimits()))
    _assert_true(len(gj["operations"]) == 1, "trailing junk advances, ops intact")



def _test_auto_types_waves() raises:
    """Witnesses for the graphql/types.mojo auto-mutant classes.

    Sections: the execution budget boundaries (exactly-at-cap is
    accepted, above-cap raises, plan_call's second call at the cap),
    the input-validation boundary quartet (node/depth/keys/list/
    bytes exactly at their caps), the free-the-null-budget no-op,
    the subscription channel rules (named multi-op doc, query doc
    routed away, single-field ok), the dropped inline fragment,
    the nested child-type lookup that type resolvers hang off, and
    the SDL emitter (descriptions, non-null marks, enum blocks).
    """
    # -- budget boundaries (361/368) --
    var b1 = _budget_new(GraphQLLimits(max_depth=2, max_expanded_nodes=100))
    _budget_node(b1, 2)  # exactly at the depth cap: accepted
    _budget_free(b1)
    var b2 = _budget_new(GraphQLLimits(max_depth=2, max_expanded_nodes=100))
    var raised = False
    try:
        _budget_node(b2, 3)
    except err_a:
        raised = True
        _assert_true(
            String(err_a).find("GraphQL expansion depth budget exceeded") != -1,
            "depth error text: " + String(err_a),
        )
    _assert_true(raised, "depth above the cap must raise")
    _budget_free(b2)

    var budget = _ExecutionBudget(GraphQLLimits(max_resolver_calls=1))
    budget.plan_call()  # first call under the cap
    var raised2 = False
    try:
        budget.plan_call()
    except err_b:
        raised2 = True
    _assert_true(raised2, "the second plan_call at the cap must raise")
    var plan_raised = ""
    try:
        var pb2 = _ExecutionBudget(GraphQLLimits(max_resolver_calls=1))
        pb2.plan_call()
        pb2.plan_call()
    except err_p:
        plan_raised = String(err_p)
    _assert_true(
        plan_raised.find("GraphQL resolver call budget exceeded during preflight") != -1,
        "preflight error is pinned verbatim: " + plan_raised,
    )


    # -- _budget_free(0) is a no-op (408) --
    _budget_free(0)

    # -- _validate_input boundary quartet (444/448/450/454/461/468) --
    _validate_input(
        PythonObject("x"),
        GraphQLLimits(max_depth=0, max_expanded_nodes=1, max_input_bytes=1000),
        10,
    )  # the scalar root sits exactly on the node and depth caps
    var d4 = Python.evaluate("{'1':'a','2':'b','3':'c','4':'d'}")
    _validate_input(
        d4, GraphQLLimits(max_depth=5, max_expanded_nodes=5, max_input_bytes=1000),
        10,
    )  # 4 keys fit the remaining capacity of 4 exactly
    var l4 = Python.evaluate("['a','b','c','d']")
    _validate_input(
        l4, GraphQLLimits(max_depth=5, max_expanded_nodes=5, max_input_bytes=1000),
        10,
    )  # 4 list items, same boundary
    _validate_input(
        PythonObject("x"), GraphQLLimits(max_input_bytes=100), 99,
    )  # query bytes + payload lands exactly on the byte cap
    var raised3 = False
    try:
        _validate_input(PythonObject("x"), GraphQLLimits(max_input_bytes=100), 500)
    except err_c:
        raised3 = True
        _assert_true(
            String(err_c).find("GraphQL input byte budget exceeded") != -1,
            "byte error text: " + String(err_c),
        )
    _assert_true(raised3, "input over the byte budget must raise")
    var deep = Python.evaluate("{'a': {'b': {'c': 1}}}")
    var raised_d = False
    try:
        _validate_input(deep, GraphQLLimits(max_depth=2, max_expanded_nodes=50), 10)
    except err_d:
        raised_d = True
        _assert_true(
            String(err_d).find("GraphQL input depth budget exceeded") != -1,
            "input depth error text: " + String(err_d),
        )
    _assert_true(raised_d, "input nesting over the depth cap must raise")

    var fat_dict = Python.evaluate("{'1':1,'2':2,'3':3,'4':4,'5':5,'6':6}")
    var raised_n1 = False
    try:
        _validate_input(fat_dict, GraphQLLimits(max_expanded_nodes=5, max_depth=9), 10)
    except err_n1:
        raised_n1 = True
        _assert_true(
            String(err_n1).find("GraphQL input node budget exceeded") != -1,
            "dict node error text: " + String(err_n1),
        )
    _assert_true(raised_n1, "a dict over the node cap must raise")

    var fat_list = Python.evaluate("[1,2,3,4,5,6]")
    var raised_n2 = False
    try:
        _validate_input(fat_list, GraphQLLimits(max_expanded_nodes=5, max_depth=9), 10)
    except err_n2:
        raised_n2 = True
        _assert_true(
            String(err_n2).find("GraphQL input node budget exceeded") != -1,
            "list node error text: " + String(err_n2),
        )
    _assert_true(raised_n2, "a list over the node cap must raise")
    # 449 is the pop-time node charge, distinct from the branch-cap
    # checks: a mixed tree whose leaves pop one past the cap.
    var mixed = Python.evaluate("{'k1': ['x', 'y'], 'k2': ['z']}")
    var raised_m = False
    try:
        _validate_input(mixed, GraphQLLimits(max_expanded_nodes=5, max_depth=9), 10)
    except err_m:
        raised_m = True
        _assert_true(
            String(err_m).find("GraphQL input node budget exceeded") != -1,
            "pop-time node error text: " + String(err_m),
        )
    _assert_true(raised_m, "a mixed tree that pops past the cap raises 449")
    # validate triggers disabled pending isolation

    # -- subscription channel rules (1148/1166/1187/1194) --
    var poller = Python.evaluate("lambda a, c, cur: {'events': [], 'cursor': None}")
    var sschema = GraphQLSchema("sub_demo")
    var ufields = Python.list()
    _ = ufields.append(FieldDef.string("name").to_py())
    sschema.object_type("User", ufields, "A user")
    var rfn = Python.evaluate("lambda a,c: [{'name':'Alice'}]")
    sschema.query("users", "[User]", rfn)
    sschema.subscription("ticker", "String!", poller)

    var r1 = sschema.subscribe(
        "subscription S { ticker } query Q { users }", "S", Python.dict(),
    )
    _assert_true(String(r1["kind"]) == "ok", "named subscription resolves")

    var r2 = sschema.subscribe("{ users { name } }", "", Python.dict())
    _assert_true(
        String(r2["kind"]) == "not_subscription",
        "a query document is routed to execute",
    )

    var r3 = sschema.subscribe("subscription { ticker }", "", Python.dict())
    _assert_true(String(r3["kind"]) == "ok", "single-field subscription is ok")
    # -- a dropped inline fragment keeps execution clean (1464) --
    var fschema = GraphQLSchema("frag_demo")
    var ffields = Python.list()
    _ = ffields.append(FieldDef.string("name").to_py())
    fschema.object_type("User", ffields, "A user")
    var ofields = Python.list()
    _ = ofields.append(FieldDef.string("zz").to_py())
    fschema.object_type("Other", ofields)  # exists, but is not User
    var f_rfn = Python.evaluate("lambda a,c: [{'name':'Alice','email':'alice@x.com'}]")
    fschema.query("users", "[User]", f_rfn)
    var r5 = fschema.execute(
        "{ users { name ... on Other { zz } } }", Python.dict(),
    )
    _assert_true(
        String(r5["data"]["users"][0]["name"]) == "Alice",
        "the mismatched fragment is dropped wholesale",
    )


    # -- a matching inline fragment must contribute its fields (1464) --
    var r4 = fschema.execute(
        "{ users { ... on User { name } } }", Python.dict(),
    )
    _assert_true(
        String(r4["data"]["users"][0]["name"]) == "Alice",
        "the matching inline fragment keeps its field",
    )
    _assert_true(
        String(r4["data"]["users"][0]).find("email") == -1,
        "the collected sub-selection filters, it does not pass through",
    )


    # -- nested child-type lookup drives the child's resolvers (1543) --
    var pschema = GraphQLSchema("profile_demo")
    var pfields = Python.list()
    _ = pfields.append(FieldDef.string("first").to_py())
    pschema.object_type("Profile", pfields)
    var ufields2 = Python.list()
    _ = ufields2.append(FieldDef("profile", "Profile").to_py())
    pschema.object_type("User", ufields2)
    var prfn = Python.evaluate("lambda a,c: [{'profile': {'first': 'Ada'}}]")
    pschema.query("users", "[User]", prfn)
    var first_resolver = Python.evaluate("lambda a, src: src.upper()")
    pschema.resolver("Profile", "first", first_resolver)
    var r6 = pschema.execute("{ users { profile { first } } }", Python.dict())
    _assert_true(
        String(r6["data"]["users"][0]["profile"]["first"]) == "ADA",
        "the child type's resolver fires through the declared type",
    )

    # -- the SDL emitter (1826/1835/1839) --
    var sdl_schema = GraphQLSchema("sdl_demo")
    var sdl_fields = Python.list()
    _ = sdl_fields.append(FieldDef.string("name").to_py())
    var age = FieldDef.int("age")
    age.non_null()
    _ = sdl_fields.append(age.to_py())
    sdl_schema.object_type("User", sdl_fields, "A user type")
    var plain_fields = Python.list()
    _ = plain_fields.append(FieldDef.string("zz").to_py())
    sdl_schema.object_type("Plain", plain_fields)  # no description
    var enums = Python.list()
    _ = enums.append("ACTIVE")
    _ = enums.append("INACTIVE")
    sdl_schema.enum_type("Status", enums)
    var sdl = sdl_schema.to_sdl()
    _assert_true(
        _sdl_contains(sdl, '"""A user type"""'),
        "the object description is emitted",
    )
    _assert_true(
        not _sdl_contains(sdl, '""""""'),
        "no empty description fence for undescribed types",
    )
    _assert_true(_sdl_contains(sdl, "age: Int!"), "the non-null mark survives")
    _assert_true(_sdl_contains(sdl, "enum Status {"), "the enum block is emitted")
    _assert_true(_sdl_contains(sdl, "ACTIVE"), "enum values are listed")



def _sys_pop_keys() raises:
    var sys_mod = Python.import_module("sys")
    var pop = Python.evaluate("lambda s, k: s.__dict__.pop(k, None)")
    _ = pop(sys_mod, "_nova_graphql")
    _ = pop(sys_mod, "_nova_graphql_http")
    _ = pop(sys_mod, "_nova_graphql_sub")


def _test_auto_http_glue_waves() raises:
    """The GraphQL-over-HTTP glue's sys-module contracts, purely.

    The glue keeps its state on ``sys`` module attributes: an
    unmounted state raises the mount error, the HTTP tuning dict
    falls back to documented defaults, and the subscription runtime
    is built once and cached.  No HTTP harness needed.
    """
    _sys_pop_keys()

    # -- _gql_state without a mount raises the mount error (28) --
    var raised = False
    try:
        var _ = _gql_state()
    except err_g1:
        raised = True
        _assert_true(String(err_g1).find("not mounted") != -1, "unmounted state says so")
    _assert_true(raised, "_gql_state without a mount must raise")

    # -- _gql_http_cfg defaults when nothing is mounted (63) --
    _sys_pop_keys()
    var cfg = _gql_http_cfg()
    _assert_true(Int(py=Python.int(cfg["poll_ms"])) == 1000, "default poll_ms")
    _assert_true(Int(py=Python.int(cfg["max_ms"])) == 0, "default max_ms")

    # -- _subscription_runtime builds once and is cached (82) --
    _sys_pop_keys()
    var r1 = _subscription_runtime()
    var r2 = _subscription_runtime()
    _assert_true(
        Int(py=Python.int(
            Python.evaluate("lambda a, b: int(a is b)")(r1, r2)
        )) == 1,
        "the subscription runtime is built once",
    )

def test_parser_budget_errors_and_bool() raises:
    """Budget rejections name their limit; false parses to False."""
    var zero = GraphQLLimits(max_depth=0)
    var caught = False
    try:
        _ = _tokenize("{ a }", zero)
    except err:
        caught = True
        _assert_true(
            String(err).find("GraphQL budget limits must be positive") != -1,
            "validate names the violated invariant: " + String(err),
        )
    _assert_true(caught, "a non-positive limit is rejected")

    var tight_bytes = GraphQLLimits(max_input_bytes=4)
    caught = False
    try:
        _ = _tokenize("{ a }", tight_bytes)
    except err:
        caught = True
        _assert_true(
            String(err).find("GraphQL input byte budget exceeded") != -1,
            "the byte-budget error names its budget: " + String(err),
        )
    _assert_true(caught, "an oversized input is rejected")

    var tight_tokens = GraphQLLimits(max_tokens=2)
    caught = False
    try:
        _ = _tokenize("{ a b c }", tight_tokens)
    except err:
        caught = True
        _assert_true(
            String(err).find("GraphQL token budget exceeded") != -1,
            "the token-budget error names its budget: " + String(err),
        )
    _assert_true(caught, "a token-heavy input is rejected")

    var bf = _parse_document(
        _tokenize("{ a(flag: false) }", GraphQLLimits())
    )
    var flag = bf["operations"][0]["selections"][0]["args"]["flag"]
    _assert_true(String(flag) == "False", "false parses to False, got " + String(flag))


def test_type_surface_pins() raises:
    """Scalars, subscription rejection, variables and aliases keep names."""
    _assert_true(_type_is_scalar("String"), "String is a scalar")
    _assert_true(_type_is_scalar("Boolean"), "Boolean is a scalar")
    _assert_true(not _type_is_scalar("Widget"), "custom names are not scalars")

    var sub = _budget_schema("sub", GraphQLLimits())
    var sub_doc = sub.execute(
        "subscription S { ticker }", Python.dict()
    )
    _assert_true(
        String(sub_doc["errors"][0]["message"]).find("SSE channel") != -1,
        "the subscription rejection names the SSE channel: "
        + String(sub_doc["errors"][0]["message"]),
    )

    var aliased = _budget_schema("alias", GraphQLLimits())
    var out = aliased.execute("{ users { handle: name } }", Python.dict())
    var users = out["data"]["users"]
    _assert_true(
        users[0].__contains__("handle")
        and not users[0].__contains__("name"),
        "the aliased field is keyed by the alias only",
    )

    var nulling = GraphQLSchema("nullout", GraphQLLimits())
    var nfields = Python.list()
    _ = nfields.append(FieldDef.id("id").to_py())
    _ = nfields.append(FieldDef.string("name").to_py())
    nulling.object_type("User", nfields)
    var none_resolver = Python.evaluate("lambda a,c: None")
    nulling.query("users", "[User]", none_resolver)
    var nout = nulling.execute("{ users { id } }", Python.dict())
    _assert_true(String(nout["data"]["users"]) == "None",
        "a None resolver result stays null: " + String(nout["data"]["users"]),
    )


def main() raises:
    test_type_surface_pins()
    test_parser_budget_errors_and_bool()
    test_tokenizer_delimiter_budget()
    _test_auto_graphql_waves()
    _test_auto_types_waves()
    _test_auto_http_glue_waves()
    test_execution_budget()
    print("=== GraphQL Tests ===")
    print()
    test_type_kind_scalar()
    test_type_kind_object()
    test_type_kind_enum()
    test_field_def_string()
    test_field_def_int()
    test_field_def_non_null()
    test_field_def_to_py()
    test_schema_create()
    test_schema_object_type()
    test_schema_enum_type()
    test_schema_query_execution()
    test_schema_introspection()
    test_schema_typename()
    test_to_sdl()
    test_to_sdl_includes_subscription()
    test_to_sdl_omits_subscription_when_absent()
    test_document_parser_shapes()
    test_introspection_reports_subscription_type()
    test_introspection_omits_subscription_type_when_absent()
    test_empty_query()
    test_unknown_field()
    test_nested_selection()
    test_mutation_execution()
    test_query_args()
    test_multi_top_fields()
    test_named_operation()
    test_type_resolver()
    test_variables_and_directives()
    test_directives_on_fields()
    test_directive_missing_if_and_raising_handler()
    test_fragment_spread()
    test_inline_fragment()
    test_fragment_level_directive()
    test_nested_args_to_type_resolver()
    test_sdl_mutation()
    test_introspection_mutation_type()
    test_inline_type_condition_mismatch()
    test_named_fragment_type_mismatch()
    test_unknown_nested_field_validation()
    test_scalar_subselection_validation()
    test_unknown_fragment_validation()
    test_unknown_directive_validation()
    test_directive_wrong_location()
    test_custom_directive_field()
    test_custom_directive_inline_fragment()
    test_batch_loader_list_n1()
    test_batch_loader_dedup_and_missing_keys()
    test_batch_loader_single_object()
    test_batch_loader_keeps_present_field()
    test_batch_loader_raising_is_dropped()
    test_batch_loader_missing_key_value()
    test_resolver_returns_json_string()
    test_error_elements_are_objects()
    test_execute_document_returns_value()
    test_alias_is_the_response_key()
    test_fragment_on_root_type()
    test_depth_budget_refuses_deep_documents()
    test_state_roundtrip()
    test_limits_validate_rejects_nonpositive()

    print()
    print("-" * 60)
    print("ALL GRAPHQL TESTS PASSED (59 tests)")
