# ── GraphQL tests ────────────────────────────────────────────────────
# Tests for schema definition, type system, query execution, and introspection.

from std.python import Python, PythonObject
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
    _assert_equal_str(String(data["__typename"]), "test-app", "typename matches")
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


def test_variables_and_directives() raises:
    var schema = GraphQLSchema("demo")
    var fields = Python.list()
    _ = fields.append(FieldDef.string("name").to_py())
    schema.object_type("User", fields)
    var users_resolver = Python.evaluate(
        "lambda a,c: [{'name':'Alice'}] if a.get('id') is None else "
        "[{'name':'N' + str(a['id'])}]"
    )
    schema.query("users", "[User]", users_resolver)

    var doc = "query ($id: Int) { users(id: $id) @skip(if: false) { name } }"
    var result = schema.execute(doc, Python.dict())
    var errors = result["errors"]
    _assert_equal_int(len(errors), 0, "variables/directives skipped")
    var data = result["data"]
    var users = data["users"]
    _assert_equal_int(len(users), 1, "one user")
    _assert_equal_str(String(users[0]["name"]), "Alice", "var ref resolved to None")
    print("[OK] test_variables_and_directives passed")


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


def main() raises:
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
    test_empty_query()
    test_unknown_field()
    test_nested_selection()
    test_mutation_execution()
    test_query_args()
    test_multi_top_fields()
    test_named_operation()
    test_type_resolver()
    test_variables_and_directives()
    test_sdl_mutation()
    test_introspection_mutation_type()
    print()
    print("-" * 60)
    print("ALL GRAPHQL TESTS PASSED (25/25)")
