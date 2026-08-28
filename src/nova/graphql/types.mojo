# ── GraphQL — schema‑first GraphQL engine for Nova ────────────────────
# Provides a type system, schema definition, query execution, and
# introspection support — all via a declarative Mojo API.
#
# Usage::
#
#     var schema = GraphQLSchema("demo")
#     schema.object_type("User", [
#         FieldDef.string("name"),
#         FieldDef.string("email"),
#         FieldDef.int("age"),
#     ])
#     schema.query("users", "[User!]!", users_resolver)
#     schema.mutation("createUser", "User", create_user_resolver)
#     var result = schema.execute('{ users { name email } }', context)
#
# The document parser is a pure-Mojo recursive-descent parser: it
# supports nested selection sets, field arguments, multiple top-level
# fields, named operations, and skips directives/variables. Mutations
# are registered and executed separately from queries.

from std.python import Python, PythonObject


# ── Type kind enum ──────────────────────────────────────────────────


struct TypeKind(Copyable, ImplicitlyCopyable):
    """GraphQL type kind constants."""
    var value: String

    def __init__(out self) raises:
        self.value = ""

    @staticmethod
    def scalar() raises -> Self:
        var s = Self()
        s.value = "SCALAR"
        return s^

    @staticmethod
    def object_() raises -> Self:
        var s = Self()
        s.value = "OBJECT"
        return s^

    @staticmethod
    def enum_() raises -> Self:
        var s = Self()
        s.value = "ENUM"
        return s^

    @staticmethod
    def input_object() raises -> Self:
        var s = Self()
        s.value = "INPUT_OBJECT"
        return s^

    @staticmethod
    def list_() raises -> Self:
        var s = Self()
        s.value = "LIST"
        return s^

    @staticmethod
    def non_null() raises -> Self:
        var s = Self()
        s.value = "NON_NULL"
        return s^


# ── Field definition ────────────────────────────────────────────────


struct FieldDef(Copyable, ImplicitlyCopyable):
    """Definition of a single field on a GraphQL type."""
    var name: String
    var type_name: String
    var description: String
    var is_list: Bool
    var is_non_null: Bool

    def __init__(out self, name: String = "", type_name: String = ""):
        self.name = name
        self.type_name = type_name
        self.description = ""
        self.is_list = False
        self.is_non_null = False

    @staticmethod
    def string(name: String) -> Self:
        var f = Self()
        f.name = name
        f.type_name = "String"
        return f^

    @staticmethod
    def int(name: String) -> Self:
        var f = Self()
        f.name = name
        f.type_name = "Int"
        return f^

    @staticmethod
    def float(name: String) -> Self:
        var f = Self()
        f.name = name
        f.type_name = "Float"
        return f^

    @staticmethod
    def boolean(name: String) -> Self:
        var f = Self()
        f.name = name
        f.type_name = "Boolean"
        return f^

    @staticmethod
    def id(name: String) -> Self:
        var f = Self()
        f.name = name
        f.type_name = "ID"
        return f^

    def non_null(mut self) raises:
        self.is_non_null = True

    def list_type(mut self) raises:
        self.is_list = True

    def describe(mut self, desc: String) raises:
        self.description = desc

    def to_py(self) raises -> PythonObject:
        var d = Python.dict()
        _ = d.__setitem__("name", value=PythonObject(self.name))
        _ = d.__setitem__("type", value=PythonObject(self.type_name))
        _ = d.__setitem__("description", value=PythonObject(self.description))
        _ = d.__setitem__("is_list", value=Python.int(self.is_list))
        _ = d.__setitem__("is_non_null", value=Python.int(self.is_non_null))
        return d


# ── Type definition ─────────────────────────────────────────────────


struct ObjectType(Copyable, ImplicitlyCopyable):
    """A GraphQL Object type with fields."""
    var name: String
    var description: String
    var fields: PythonObject  # Python list of FieldDef py dicts

    def __init__(out self, name: String = "") raises:
        self.name = name
        self.description = ""
        self.fields = Python.list()


# ── Enum type ───────────────────────────────────────────────────────


struct EnumType(Copyable, ImplicitlyCopyable):
    """A GraphQL Enum type with values."""
    var name: String
    var description: String
    var values: PythonObject  # Python list of value names

    def __init__(out self, name: String = "") raises:
        self.name = name
        self.description = ""
        self.values = Python.list()


# ── Input type ──────────────────────────────────────────────────────


struct InputType(Copyable, ImplicitlyCopyable):
    """A GraphQL Input type with fields."""
    var name: String
    var fields: PythonObject  # Python list of FieldDef py dicts

    def __init__(out self, name: String = "") raises:
        self.name = name
        self.fields = Python.list()


# ── Query document tokenizer ────────────────────────────────────────


def _char_at(s: String, i: Int) raises -> Int:
    """ASCII code of the byte at *i*, or -1 when out of range."""
    if i < 0 or i >= s.byte_length():
        return -1
    return ord(String(s[byte = i:i + 1]))


def _is_ws(c: Int) -> Bool:
    return c == 32 or c == 9 or c == 10 or c == 13


def _is_ident_start(c: Int) -> Bool:
    return (c >= 97 and c <= 122) or (c >= 65 and c <= 90) or c == 95


def _is_ident_char(c: Int) -> Bool:
    return _is_ident_start(c) or (c >= 48 and c <= 57)


def _is_digit(c: Int) -> Bool:
    return c >= 48 and c <= 57


def _tokenize(query: String) raises -> PythonObject:
    """Tokenize a GraphQL document into a Python list of [kind, value]."""
    var tokens = Python.list()
    var n = query.byte_length()
    var i = 0
    while i < n:
        var c = _char_at(query, i)
        if _is_ws(c):
            i += 1
            continue
        # Single-character punctuation tokens
        var simple = Python.evaluate(
            "lambda c: {123:'{',125:'}',40:'(',41:')',58:':',44:',',"
            "91:'[',93:']',33:'!',64:'@',36:'$',46:'.'}.get(c,'')"
        )(Python.int(c))
        if String(simple) != "":
            var t = Python.list()
            _ = t.append(PythonObject(String(simple)))
            _ = t.append(PythonObject(String(simple)))
            _ = tokens.append(t)
            i += 1
            continue
        # String literal ("..." or '...')
        if c == 34 or c == 39:
            var quote = c
            var j = i + 1
            var sb = String()
            while j < n:
                var cc = _char_at(query, j)
                if cc == 92:  # backslash escape
                    var nx = _char_at(query, j + 1)
                    if nx == 110:
                        sb = sb + "\n"
                    elif nx == 116:
                        sb = sb + "\t"
                    elif nx == 114:
                        sb = sb + "\r"
                    elif nx == 34:
                        sb = sb + "\""
                    elif nx == 39:
                        sb = sb + "'"
                    elif nx == 92:
                        sb = sb + "\\"
                    elif nx == 47:
                        sb = sb + "/"
                    else:
                        sb = sb + query[byte = j + 1:j + 2]
                    j += 2
                    continue
                if cc == quote:
                    break
                sb = sb + query[byte = j:j + 1]
                j += 1
            var t = Python.list()
            _ = t.append(PythonObject("STRING"))
            _ = t.append(PythonObject(sb))
            _ = tokens.append(t)
            i = j + 1
            continue
        # Identifier or keyword
        if _is_ident_start(c):
            var j = i
            while j < n and _is_ident_char(_char_at(query, j)):
                j += 1
            var name = String(query[byte = i:j])
            var t = Python.list()
            _ = t.append(PythonObject("IDENT"))
            _ = t.append(PythonObject(name))
            _ = tokens.append(t)
            i = j
            continue
        # Number (int or float, optional leading minus)
        if _is_digit(c) or c == 45:
            var j = i
            var is_float = False
            if c == 45:
                j += 1
            while j < n:
                var cj = _char_at(query, j)
                if _is_digit(cj):
                    j += 1
                elif (cj == 46 or cj == 101 or cj == 69) and not is_float:
                    is_float = True
                    j += 1
                else:
                    break
            var num = String(query[byte = i:j])
            var t = Python.list()
            _ = t.append(PythonObject("FLOAT" if is_float else "INT"))
            _ = t.append(PythonObject(num))
            _ = tokens.append(t)
            i = j
            continue
        # Unknown character — skip
        i += 1
    return tokens


# ── Query document parser (recursive descent) ───────────────────────


def _token_kind(tokens: PythonObject, i: Int) raises -> String:
    if i < 0 or i >= len(tokens):
        return ""
    return String(tokens[i][0])


def _token_value(tokens: PythonObject, i: Int) raises -> PythonObject:
    if i < 0 or i >= len(tokens):
        return Python.evaluate("lambda: None")()
    return tokens[i][1]


def _mk_pos() raises -> PythonObject:
    var p = Python.list()
    _ = p.append(Python.int(0))
    return p


def _pos_get(pos: PythonObject) raises -> Int:
    return Int(py=Python.int(pos[0]))


def _pos_set(pos: PythonObject, v: Int) raises:
    _ = pos.__setitem__(0, value=Python.int(v))


def _skip_until(tokens: PythonObject, pos: PythonObject, stop: String) raises:
    while _token_kind(tokens, _pos_get(pos)) != stop and _token_kind(
        tokens, _pos_get(pos)
    ) != "":
        _pos_set(pos, _pos_get(pos) + 1)
    if _token_kind(tokens, _pos_get(pos)) == stop:
        _pos_set(pos, _pos_get(pos) + 1)


def _parse_value(tokens: PythonObject, pos: PythonObject) raises -> PythonObject:
    var kind = _token_kind(tokens, _pos_get(pos))
    var i = _pos_get(pos)
    if kind == "STRING":
        var v = _token_value(tokens, i)
        _pos_set(pos, i + 1)
        return v
    if kind == "INT":
        var v = Python.int(String(_token_value(tokens, i)))
        _pos_set(pos, i + 1)
        return v
    if kind == "FLOAT":
        var v = Python.float(String(_token_value(tokens, i)))
        _pos_set(pos, i + 1)
        return v
    if kind == "IDENT":
        var v = String(_token_value(tokens, i))
        _pos_set(pos, i + 1)
        if v == "true":
            return Python.evaluate("lambda: True")()
        if v == "false":
            return Python.evaluate("lambda: False")()
        if v == "null":
            return Python.evaluate("lambda: None")()
        return PythonObject(v)  # enum value
    if kind == "[":
        _pos_set(pos, i + 1)
        var lst = Python.list()
        while _token_kind(tokens, _pos_get(pos)) != "]" and _token_kind(
            tokens, _pos_get(pos)
        ) != "":
            var item = _parse_value(tokens, pos)
            if _token_kind(tokens, _pos_get(pos)) == ",":
                _pos_set(pos, _pos_get(pos) + 1)
            _ = lst.append(item)
        if _token_kind(tokens, _pos_get(pos)) == "]":
            _pos_set(pos, _pos_get(pos) + 1)
        return lst
    if kind == "{":
        _pos_set(pos, i + 1)
        var obj = Python.dict()
        while _token_kind(tokens, _pos_get(pos)) == "IDENT":
            var key = String(_token_value(tokens, _pos_get(pos)))
            _pos_set(pos, _pos_get(pos) + 1)
            if _token_kind(tokens, _pos_get(pos)) == ":":
                _pos_set(pos, _pos_get(pos) + 1)
            var item = _parse_value(tokens, pos)
            _ = obj.__setitem__(PythonObject(key), value=item)
            if _token_kind(tokens, _pos_get(pos)) == ",":
                _pos_set(pos, _pos_get(pos) + 1)
        if _token_kind(tokens, _pos_get(pos)) == "}":
            _pos_set(pos, _pos_get(pos) + 1)
        return obj
    if kind == "$":
        # variable reference — resolve to None (no variable map support)
        _pos_set(pos, i + 1)
        if _token_kind(tokens, _pos_get(pos)) == "IDENT":
            _pos_set(pos, _pos_get(pos) + 1)
        return Python.evaluate("lambda: None")()
    # Unknown token — consume and return None
    _pos_set(pos, i + 1)
    return Python.evaluate("lambda: None")()


def _parse_arguments(tokens: PythonObject, pos: PythonObject) raises -> PythonObject:
    var args = Python.dict()
    if _token_kind(tokens, _pos_get(pos)) != "(":
        return args
    _pos_set(pos, _pos_get(pos) + 1)
    while _token_kind(tokens, _pos_get(pos)) == "IDENT":
        var key = String(_token_value(tokens, _pos_get(pos)))
        _pos_set(pos, _pos_get(pos) + 1)
        if _token_kind(tokens, _pos_get(pos)) == ":":
            _pos_set(pos, _pos_get(pos) + 1)
        var val = _parse_value(tokens, pos)
        _ = args.__setitem__(PythonObject(key), value=val)
        if _token_kind(tokens, _pos_get(pos)) == ",":
            _pos_set(pos, _pos_get(pos) + 1)
    if _token_kind(tokens, _pos_get(pos)) == ")":
        _pos_set(pos, _pos_get(pos) + 1)
    return args


def _parse_selection(tokens: PythonObject, pos: PythonObject) raises -> PythonObject:
    var kind = _token_kind(tokens, _pos_get(pos))
    if kind != "IDENT":
        # Fragment spread or directive — consume and skip
        if kind == ".":
            _pos_set(pos, _pos_get(pos) + 1)
        elif kind == "@":
            _pos_set(pos, _pos_get(pos) + 1)
            if _token_kind(tokens, _pos_get(pos)) == "IDENT":
                _pos_set(pos, _pos_get(pos) + 1)
            if _token_kind(tokens, _pos_get(pos)) == "(":
                _ = _parse_arguments(tokens, pos)
        else:
            _pos_set(pos, _pos_get(pos) + 1)
        return Python.evaluate("lambda: None")()
    var name = String(_token_value(tokens, _pos_get(pos)))
    _pos_set(pos, _pos_get(pos) + 1)
    var args = Python.dict()
    if _token_kind(tokens, _pos_get(pos)) == "(":
        args = _parse_arguments(tokens, pos)
    # Skip directives before the sub-selection (`field @dir { ... }`)
    while _token_kind(tokens, _pos_get(pos)) == "@":
        _pos_set(pos, _pos_get(pos) + 1)
        if _token_kind(tokens, _pos_get(pos)) == "IDENT":
            _pos_set(pos, _pos_get(pos) + 1)
        if _token_kind(tokens, _pos_get(pos)) == "(":
            _ = _parse_arguments(tokens, pos)
    var sub = Python.list()
    if _token_kind(tokens, _pos_get(pos)) == "{":
        sub = _parse_selection_set(tokens, pos)
    var node = Python.dict()
    _ = node.__setitem__("field", value=PythonObject(name))
    _ = node.__setitem__("args", value=args)
    _ = node.__setitem__("selections", value=sub)
    return node


def _parse_selection_set(tokens: PythonObject, pos: PythonObject) raises -> PythonObject:
    if _token_kind(tokens, _pos_get(pos)) != "{":
        return Python.list()
    _pos_set(pos, _pos_get(pos) + 1)
    var selections = Python.list()
    while _token_kind(tokens, _pos_get(pos)) != "}" and _token_kind(
        tokens, _pos_get(pos)
    ) != "":
        var sel = _parse_selection(tokens, pos)
        if sel is not None:
            _ = selections.append(sel)
    if _token_kind(tokens, _pos_get(pos)) == "}":
        _pos_set(pos, _pos_get(pos) + 1)
    return selections


def _parse_operation(tokens: PythonObject, pos: PythonObject) raises -> PythonObject:
    var op_type = "query"
    var op_name = ""
    var kind = _token_kind(tokens, _pos_get(pos))
    if kind == "IDENT":
        var kw = String(_token_value(tokens, _pos_get(pos)))
        if kw == "query" or kw == "mutation":
            op_type = kw
            _pos_set(pos, _pos_get(pos) + 1)
            var nxt = _token_kind(tokens, _pos_get(pos))
            if nxt == "IDENT":
                op_name = String(_token_value(tokens, _pos_get(pos)))
                _pos_set(pos, _pos_get(pos) + 1)
                nxt = _token_kind(tokens, _pos_get(pos))
            # Skip optional variable definitions (with or without a name)
            if nxt == "(":
                _skip_until(tokens, pos, ")")
    if _token_kind(tokens, _pos_get(pos)) != "{":
        return Python.evaluate("lambda: None")()
    var selections = _parse_selection_set(tokens, pos)
    var op = Python.dict()
    _ = op.__setitem__("type", value=PythonObject(op_type))
    _ = op.__setitem__("name", value=PythonObject(op_name))
    _ = op.__setitem__("selections", value=selections)
    return op


def _parse_document(tokens: PythonObject) raises -> PythonObject:
    """Parse a full document into a Python list of operation dicts."""
    var ops = Python.list()
    var pos = _mk_pos()
    while _token_kind(tokens, _pos_get(pos)) != "":
        var before = _pos_get(pos)
        var op = _parse_operation(tokens, pos)
        if op is not None:
            _ = ops.append(op)
        elif _pos_get(pos) == before:
            # No progress — advance to avoid an infinite loop
            _pos_set(pos, before + 1)
    return ops


# ── Introspection types ─────────────────────────────────────────────

# Built-in __Schema introspection (simplified).
# Returns a dict with types, queryType, mutationType.


# ── Schema ──────────────────────────────────────────────────────────


struct GraphQLSchema(Copyable, ImplicitlyCopyable):
    """A GraphQL schema with types and resolver map."""

    var name: String
    var types: PythonObject           # dict: type_name → type_def
    var _query_fields: PythonObject   # dict: field_name → resolver_fn
    var _mutation_fields: PythonObject  # dict: field_name → resolver_fn
    var _resolvers: PythonObject      # dict: type_name → dict: field_name → resolver_fn
    var _enum_defs: PythonObject      # dict: enum_name → values
    var _input_defs: PythonObject     # dict: input_name → fields

    def __init__(out self, name: String = "") raises:
        self.name = name
        self.types = Python.dict()
        self._query_fields = Python.dict()
        self._mutation_fields = Python.dict()
        self._resolvers = Python.dict()
        self._enum_defs = Python.dict()
        self._input_defs = Python.dict()

    # ── Type registration ──────────────────────────────────────────

    def object_type(
        mut self, name: String, fields: PythonObject, description: String = "",
    ) raises:
        """Register an Object type.

        ``fields`` must be a Python list of ``FieldDef`` py dicts (use
        ``.to_py()`` on each FieldDef before appending).
        """
        var tdef = Python.dict()
        _ = tdef.__setitem__("name", value=PythonObject(name))
        _ = tdef.__setitem__("kind", value=PythonObject("OBJECT"))
        _ = tdef.__setitem__("description", value=PythonObject(description))
        _ = tdef.__setitem__("fields", value=fields)
        _ = self.types.__setitem__(PythonObject(name), value=tdef)

        # Init resolver dict for this type
        _ = self._resolvers.__setitem__(PythonObject(name), value=Python.dict())

    def enum_type(mut self, name: String, values: PythonObject, description: String = "") raises:
        """Register an Enum type."""
        var tdef = Python.dict()
        _ = tdef.__setitem__("name", value=PythonObject(name))
        _ = tdef.__setitem__("kind", value=PythonObject("ENUM"))
        _ = tdef.__setitem__("description", value=PythonObject(description))
        _ = tdef.__setitem__("enumValues", value=values)
        _ = self.types.__setitem__(PythonObject(name), value=tdef)
        _ = self._enum_defs.__setitem__(PythonObject(name), value=values)

    def input_type(mut self, name: String, fields: PythonObject) raises:
        """Register an Input type."""
        var tdef = Python.dict()
        _ = tdef.__setitem__("name", value=PythonObject(name))
        _ = tdef.__setitem__("kind", value=PythonObject("INPUT_OBJECT"))
        _ = tdef.__setitem__("inputFields", value=fields)
        _ = self.types.__setitem__(PythonObject(name), value=tdef)
        _ = self._input_defs.__setitem__(PythonObject(name), value=fields)

    # ── Query registration ─────────────────────────────────────────

    def query(
        mut self,
        name: String,
        return_type: String,
        resolver: PythonObject,
        description: String = "",
    ) raises:
        """Register a top-level query field with its resolver.

        ``resolver`` is a Python callable that takes (args, context)
        and returns data (Python dict or list of dicts). *args* is the
        dict of parsed field arguments, e.g. ``{"id": 7}``.
        """
        var field = Python.dict()
        _ = field.__setitem__("name", value=PythonObject(name))
        _ = field.__setitem__("type", value=PythonObject(return_type))
        _ = field.__setitem__("description", value=PythonObject(description))
        _ = field.__setitem__("resolver", value=resolver)
        _ = self._query_fields.__setitem__(PythonObject(name), value=field)

    def mutation(
        mut self, name: String, return_type: String, resolver: PythonObject,
    ) raises:
        """Register a mutation field with its resolver.

        Mutations live under ``type Mutation`` and are only executed
        when the document uses the ``mutation`` operation type.
        """
        var field = Python.dict()
        _ = field.__setitem__("name", value=PythonObject(name))
        _ = field.__setitem__("type", value=PythonObject(return_type))
        _ = field.__setitem__("description", value=PythonObject(""))
        _ = field.__setitem__("resolver", value=resolver)
        _ = self._mutation_fields.__setitem__(PythonObject(name), value=field)

    # ── Resolver registration ──────────────────────────────────────

    def resolver(
        mut self, type_name: String, field_name: String, resolver: PythonObject,
    ) raises:
        """Register a field resolver for a specific type.

        Field resolvers receive ``(args, source_value)`` — *args* is
        an empty dict and *source_value* is the value produced by the
        parent resolver (or the raw dict value from the parent data).
        They are applied when a nested selection requests the field.
        """
        var get = Python.evaluate("lambda d,k: d.get(k)")
        var type_resolvers = get(self._resolvers, PythonObject(type_name))
        if type_resolvers is None or Int(py=Python.int(
            Python.evaluate("lambda o: int(o is None)")(type_resolvers)
        )) != 0:
            var new_dict = Python.dict()
            _ = new_dict.__setitem__(PythonObject(field_name), value=resolver)
            _ = self._resolvers.__setitem__(PythonObject(type_name), value=new_dict)
        else:
            _ = type_resolvers.__setitem__(PythonObject(field_name), value=resolver)

    # ── Query execution ────────────────────────────────────────────

    def execute(mut self, query: String, context: PythonObject) raises -> PythonObject:
        """Execute a GraphQL document, using its first operation.

        ``context`` is passed to every resolver as the second argument.

        Returns a Python dict: ``{"data": ..., "errors": [...]}``.
        """
        return self.execute_operation(query, "", context)

    def execute_operation(
        mut self, query: String, operation_name: String, context: PythonObject,
    ) raises -> PythonObject:
        """Execute the (named) operation of a GraphQL document.

        When *operation_name* is empty the first operation is used.
        Supports nested selections, field arguments, multiple top-level
        fields, and separate query vs. mutation field lookup.
        """
        var errors = Python.list()
        var tokens = _tokenize(query)
        var ops = _parse_document(tokens)
        if len(ops) == 0:
            _ = errors.append(PythonObject("Empty query"))
            var empty_result = Python.dict()
            _ = empty_result.__setitem__(
                "data", value=Python.evaluate("lambda: None")()
            )
            _ = empty_result.__setitem__("errors", value=errors)
            return empty_result

        var op = Python.evaluate("lambda: None")()
        if operation_name != "":
            for i in range(len(ops)):
                var nm = Python.evaluate("lambda o: o.get('name', '')")(ops[i])
                if nm is not None and String(nm) == operation_name:
                    op = ops[i]
                    break
            if op is None or Int(py=Python.int(
                Python.evaluate("lambda o: int(o is None)")(op)
            )) != 0:
                _ = errors.append(
                    PythonObject("Unknown operation: " + operation_name)
                )
                var notfound = Python.dict()
                _ = notfound.__setitem__(
                    "data", value=Python.evaluate("lambda: None")()
                )
                _ = notfound.__setitem__("errors", value=errors)
                return notfound
        else:
            op = ops[0]

        var op_type = String(op["type"])
        var selections = op["selections"]
        var fields_map = self._query_fields
        if op_type == "mutation":
            fields_map = self._mutation_fields

        var data = Python.dict()
        var get = Python.evaluate("lambda d,k: d.get(k)")
        for i in range(len(selections)):
            var sel = selections[i]
            var field_name = String(sel["field"])
            if field_name == "__schema":
                _ = data.__setitem__(
                    PythonObject("__schema"),
                    value=self._introspect_schema_data(),
                )
                continue
            if field_name == "__typename":
                _ = data.__setitem__(
                    PythonObject("__typename"), value=PythonObject(self.name)
                )
                continue
            var field_def = get(fields_map, PythonObject(field_name))
            if field_def is None or Int(py=Python.int(
                Python.evaluate("lambda o: int(o is None)")(field_def)
            )) != 0:
                _ = errors.append(PythonObject("Unknown field: " + field_name))
                continue
            var raw_data = Python.evaluate("lambda: None")()
            try:
                var resolver_fn = field_def["resolver"]
                var args = sel["args"]
                raw_data = resolver_fn(args, context)
            except:
                _ = errors.append(
                    PythonObject("Resolver error for field: " + field_name)
                )
                continue
            var return_type = String(field_def["type"])
            var filtered = self._filter_data(raw_data, sel["selections"], return_type)
            _ = data.__setitem__(PythonObject(field_name), value=filtered)

        var result = Python.dict()
        _ = result.__setitem__("data", value=data)
        _ = result.__setitem__("errors", value=errors)
        return result

    # ── Internal helpers ────────────────────────────────────────────

    def _base_type_name(mut self, type_str: String) -> String:
        """Strip wrappers like ``[User!]!`` down to ``User``."""
        var t = type_str
        while t.startswith("[") and t.byte_length() > 0:
            var inner = String(t[byte = 1:t.byte_length() - 1])
            t = inner^
        while t.endswith("!") and t.byte_length() > 0:
            var trimmed = String(t[byte = 0:t.byte_length() - 1])
            t = trimmed^
        return t

    def _field_type_name(
        mut self, parent_type: String, field_name: String,
    ) raises -> String:
        """Return the declared type name of *field_name* on *parent_type*."""
        var get = Python.evaluate("lambda d,k: d.get(k)")
        var tdef = get(self.types, PythonObject(parent_type))
        if tdef is None or Int(py=Python.int(
            Python.evaluate("lambda o: int(o is None)")(tdef)
        )) != 0:
            return ""
        var fields = Python.evaluate("lambda d: d.get('fields', None)")(tdef)
        if fields is None:
            return ""
        for i in range(len(fields)):
            var f = fields[i]
            if String(f["name"]) == field_name:
                return String(f["type"])
        return ""

    def _filter_item(
        mut self, item: PythonObject, selection: PythonObject, type_name: String,
    ) raises -> PythonObject:
        """Filter one object against a nested selection, applying type resolvers."""
        var out = Python.dict()
        var get = Python.evaluate("lambda d,k: d.get(k)")
        for j in range(len(selection)):
            var node = selection[j]
            var fname = String(node["field"])
            var sub = node["selections"]
            var val = get(item, PythonObject(fname))
            if val is None or Int(py=Python.int(
                Python.evaluate("lambda o: int(o is None)")(val)
            )) != 0:
                continue
            # Apply a registered type-level resolver (args, source_value)
            var tr = get(self._resolvers, PythonObject(type_name))
            if tr is not None and Int(py=Python.int(
                Python.evaluate("lambda o: int(o is None)")(tr)
            )) == 0:
                var res_fn = get(tr, PythonObject(fname))
                if res_fn is not None and Int(py=Python.int(
                    Python.evaluate("lambda o: int(o is None)")(res_fn)
                )) == 0:
                    var empty_args = Python.dict()
                    val = res_fn(empty_args, val)
            if len(sub) > 0:
                var child_type = self._field_type_name(type_name, fname)
                val = self._filter_data(val, sub, child_type)
            _ = out.__setitem__(PythonObject(fname), value=val)
        return out

    def _filter_data(
        mut self, data: PythonObject, selection: PythonObject, type_name: String,
    ) raises -> PythonObject:
        """Recursively filter data to only include requested fields.

        *selection* is a list of parsed field nodes ``{field, args,
        selections}``; nested nodes trigger recursive filtering and
        registered type resolvers are applied along the way.
        """
        if data is None or Int(py=Python.int(
            Python.evaluate("lambda o: int(o is None)")(data)
        )) != 0:
            return data
        if len(selection) == 0:
            return data
        var base = self._base_type_name(type_name)
        var _is_list = Python.evaluate("lambda x: int(isinstance(x, list))")(data)
        if Int(py=Python.int(_is_list)) != 0:
            var out = Python.list()
            for i in range(len(data)):
                _ = out.append(self._filter_item(data[i], selection, base))
            return out
        return self._filter_item(data, selection, base)

    def _introspect_schema_data(mut self) raises -> PythonObject:
        """Return a simplified __schema dict (types, queryType, mutationType)."""
        var schema = Python.dict()
        var _types = Python.list()

        # Add built-in scalars
        var scalars = Python.list()
        _ = scalars.append("String")
        _ = scalars.append("Int")
        _ = scalars.append("Float")
        _ = scalars.append("Boolean")
        _ = scalars.append("ID")
        for i in range(len(scalars)):
            var st = Python.dict()
            _ = st.__setitem__("kind", value=PythonObject("SCALAR"))
            _ = st.__setitem__("name", value=scalars[i])
            _ = _types.append(st)

        # Add registered types
        var keys = Python.evaluate("lambda d: list(d.keys())")(self.types)
        for i in range(len(keys)):
            _ = _types.append(self.types[keys[i]])

        _ = schema.__setitem__("types", value=_types)

        # queryType
        var query_type = Python.dict()
        _ = query_type.__setitem__("name", value=PythonObject("Query"))
        _ = query_type.__setitem__("fields", value=self._query_fields)
        _ = schema.__setitem__("queryType", value=query_type)

        # mutationType
        var mutation_type = Python.dict()
        _ = mutation_type.__setitem__("name", value=PythonObject("Mutation"))
        _ = mutation_type.__setitem__("fields", value=self._mutation_fields)
        _ = schema.__setitem__("mutationType", value=mutation_type)

        return schema

    def _introspect_schema(mut self) raises -> PythonObject:
        """Return a simplified __schema introspection result."""
        var result = Python.dict()
        var data = Python.dict()
        _ = data.__setitem__("__schema", value=self._introspect_schema_data())
        _ = result.__setitem__("data", value=data)
        var errors = Python.list()
        _ = result.__setitem__("errors", value=errors)
        return result

    # ── Schema representation ───────────────────────────────────────

    def to_sdl(mut self) raises -> String:
        """Generate a simplified GraphQL SDL representation."""
        var sdl = "schema {\n  query: Query\n"
        var has_mutation = len(self._mutation_fields) > 0
        if has_mutation:
            sdl += "  mutation: Mutation\n"
        sdl += "}\n\n"

        var keys = Python.evaluate("lambda d: list(d.keys())")(self.types)
        for i in range(len(keys)):
            var t = self.types[keys[i]]
            var kind = String(t["kind"])
            var name = String(t["name"])
            var desc = String(t.get("description", ""))

            if kind == "OBJECT":
                if desc.byte_length() > 0:
                    sdl += '\"\"\"' + desc + '\"\"\"\n'
                sdl += "type " + name + " {\n"
                var fields = t["fields"]
                if fields is not None and len(fields) > 0:
                    for j in range(len(fields)):
                        var f = fields[j]
                        var fname = String(f["name"])
                        var ftype = String(f["type"])
                        if Int(py=Python.int(f["is_non_null"])) != 0:
                            ftype += "!"
                        sdl += "  " + fname + ": " + ftype + "\n"
                sdl += "}\n\n"
            elif kind == "ENUM":
                sdl += "enum " + name + " {\n"
                var vals = self._enum_defs[name]
                for j in range(len(vals)):
                    sdl += "  " + String(vals[j]) + "\n"
                sdl += "}\n\n"

        # Query type
        sdl += "type Query {\n"
        var qkeys = Python.evaluate("lambda d: list(d.keys())")(self._query_fields)
        for i in range(len(qkeys)):
            var f = self._query_fields[qkeys[i]]
            var fname = String(f["name"])
            var ftname = String(f["type"])
            sdl += "  " + fname + ": " + ftname + "\n"
        sdl += "}"

        # Mutation type
        if has_mutation:
            sdl += "\n\ntype Mutation {\n"
            var mkeys = Python.evaluate(
                "lambda d: list(d.keys())")(self._mutation_fields)
            for i in range(len(mkeys)):
                var f = self._mutation_fields[mkeys[i]]
                var fname = String(f["name"])
                var ftname = String(f["type"])
                sdl += "  " + fname + ": " + ftname + "\n"
            sdl += "}"

        return sdl

    # ── State export / restore (HTTP mounting) ─────────────────────

    def export_state(mut self) raises -> PythonObject:
        """Snapshot the schema into a Python dict for ``nova.graphql.http``.

        The returned dict holds live references to the Python-backed
        collections (types / query fields / resolvers / enums / inputs),
        so a restored schema stays in sync with the original.  Used by
        ``GraphQLHandler`` to mount a schema over HTTP without requiring
        the route handler (a thin closure) to capture the schema value.
        """
        var st = Python.dict()
        _ = st.__setitem__("name", value=PythonObject(self.name))
        _ = st.__setitem__("types", value=self.types)
        _ = st.__setitem__("query_fields", value=self._query_fields)
        _ = st.__setitem__("mutation_fields", value=self._mutation_fields)
        _ = st.__setitem__("resolvers", value=self._resolvers)
        _ = st.__setitem__("enum_defs", value=self._enum_defs)
        _ = st.__setitem__("input_defs", value=self._input_defs)
        return st

    @staticmethod
    def from_state(st: PythonObject) raises -> GraphQLSchema:
        """Rebuild a schema from an ``export_state()`` snapshot."""
        var schema = GraphQLSchema(String(st["name"]))
        schema.types = st["types"]
        schema._query_fields = st["query_fields"]
        schema._mutation_fields = st["mutation_fields"]
        schema._resolvers = st["resolvers"]
        schema._enum_defs = st["enum_defs"]
        schema._input_defs = st["input_defs"]
        return schema^
