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
# fields, named operations, variables (via the executor's variables
# map), named + inline fragments, and the built-in ``@skip`` /
# ``@include`` directives. Mutations are registered and executed
# separately from queries; subscription fields (registered via
# :meth:`GraphQLSchema.subscription`) run over the SSE channel mounted
# by :class:`nova.graphql.http.GraphQLHandler` — call
# :meth:`GraphQLSchema.subscribe` to prepare one.
#
# Before execution every document is statically collected against the
# schema: fragment spreads and inline fragments only contribute their
# selection set when the fragment's type condition matches the
# enclosing object type (unmatched conditions are dropped, matching
# GraphQL's abstract-type semantics as far as this engine models
# them), unknown fields / fragments / fragment types / directive
# names are validation errors, and registered custom directives (see
# :meth:`GraphQLSchema.directive`) can gate any field or fragment
# node at runtime through a Python handler.

from std.ffi import external_call
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc
from std.python import Python, PythonObject
from json.prelude import Value, dumps, loads

from nova.py_capi import py_dict_contains
from nova.graphql.parser import (
    GraphQLLimits,
    _parse_document,
    _tokenize,
)


# ── Execution helpers (module-level) ─────────────────────────────────
#
# A query touches these on every field: each one used to compile a lambda
# per call, 53 in this module.  Bound attributes (``d.get``, ``d.keys``,
# ``builtins.list``) compile nothing, and the predicates below are single
# C calls.
#
# The two ``isinstance`` checks are the only ones still paying for a
# Python lookup: ``PyList_Check`` / ``PyDict_Check`` are macros with no
# symbol to link against, so the type object comes from ``builtins`` and
# the answer from ``PyObject_IsInstance`` — exact, subclasses included,
# unlike a duck-typed probe (a str answers to the sequence protocol, and
# resolvers are free to return one).


def _py_is_list(obj: PythonObject) raises -> Bool:
    """True when *obj* is a Python list."""
    var builtins = Python.import_module("builtins")
    return external_call["PyObject_IsInstance", Int32](obj, builtins.list) > 0


def _py_is_dict(obj: PythonObject) raises -> Bool:
    """True when *obj* is a Python dict."""
    var builtins = Python.import_module("builtins")
    return external_call["PyObject_IsInstance", Int32](obj, builtins.dict) > 0


def _py_keys(obj: PythonObject) raises -> PythonObject:
    """The keys of a Python dict, as a Python list."""
    return Python.import_module("builtins").list(obj.keys())


def _py_get(obj: PythonObject, key: String, default: PythonObject) raises -> PythonObject:
    """``dict.get()`` over Python interop."""
    return obj.get(PythonObject(key), default)


def _py_none() raises -> PythonObject:
    """A Python ``None`` object."""
    return PythonObject(None)


def _is_py_none(obj: PythonObject) raises -> Bool:
    """True when *obj* is Python ``None``."""
    return external_call["Py_IsNone", Int32](obj) != 0


def _py_is_str(obj: PythonObject) raises -> Bool:
    """True when *obj* is a Python ``str``."""
    var builtins = Python.import_module("builtins")
    return external_call["PyObject_IsInstance", Int32](obj, builtins.str) > 0


# ── JSON helpers (V2-14) ───────────────────────────────────────────
#
# Execution keeps its data in ``json.Value``; these four are the only
# places a Python object crosses that line.


def _py_dumps(obj: PythonObject) raises -> String:
    """``json.dumps(obj, ensure_ascii=False, default=str)``.

    No ``Python.evaluate``: this runs per conversion, and compiling a
    snippet every time is the one thing the hot-path gate counts.
    """
    var json = Python.import_module("json")
    return String(
        json.dumps(
            obj,
            ensure_ascii=False,
            default=Python.import_module("builtins").str,
        )
    )


def _py_to_value(obj: PythonObject) raises -> Value:
    """A JSON-able Python object as a ``Value``."""
    return loads(_py_dumps(obj))


def _value_to_py(value: Value) raises -> PythonObject:
    """A ``Value`` as Python objects (for callables written in Python)."""
    var json = Python.import_module("json")
    return json.loads(PythonObject(dumps(value)))


def _gql_error_obj(message: String, path: String = "") raises -> Value:
    """One error element: ``{"message": ...}``, plus ``path`` when known.

    The engine emitted **three** shapes for one concept until V2-14:
    the schema path appended bare strings, the http-level 400s carried
    ``{"message": ...}``, and the SSE error frame carried an object
    again — and ``docs/graphql_http.md`` showed the string one.  This
    is the shape the spec asks for and the other two already used;
    *path* is the selection path when the engine knows which field
    failed (validation errors are document-level and carry none).
    """
    var err = loads("{}")
    err.set("message", Value(message))
    if path != "":
        var arr = loads("[]")
        var seg = Value(path)
        arr.append(seg)
        err.set("path", arr)
    return err^


def _gql_is_null(value: Value) raises -> Bool:
    """True when *value* is JSON null (a field with no value)."""
    return value.is_null()


def _value_has_key(obj: Value, key: String) raises -> Bool:
    """True when JSON object *obj* carries *key*."""
    if not obj.is_object():
        return False
    var keys = obj.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def _value_member(obj: Value, key: String) raises -> Value:
    """*obj*'s *key*; JSON null when *obj* is not an object or has no key."""
    if not _value_has_key(obj, key):
        return loads("null")
    return obj[key].copy()


def _py_errors(str_errors: PythonObject) raises -> PythonObject:
    """Validation errors (bare strings) as ``{"message": ...}`` objects."""
    var out = Python.list()
    for i in range(len(str_errors)):
        _ = out.append(_value_to_py(_gql_error_obj(String(str_errors[i]))))
    return out


def _py_error_list(message: String) raises -> PythonObject:
    """A Python list holding one error object ``{"message": ...}``.

    :meth:`GraphQLSchema.subscribe` reports through Python dicts; the
    error elements are the same objects :meth:`execute_document`
    produces (V2-14).
    """
    var out = Python.list()
    _ = out.append(_value_to_py(_gql_error_obj(message)))
    return out


def _resolver_value(raw: PythonObject) raises -> Value:
    """What a resolver returned, as a ``Value``.

    The contract since 2.0: **a resolver returns the field's data as a
    JSON document in a String** — ``'{"name": "ada"}'``, ``'[1, 2]'``,
    ``'42'``, ``None`` for null.  That is one ``loads``, with no Python
    serializer in the path at all.

    A String that is not a JSON document is the string value itself
    (``return "Ada Lovelace"`` — the shape every 1.x resolver used for
    a scalar).  A Python object (dict / list / scalar) is still
    accepted and converted through Python ``json.dumps``: the 1.x
    shape, and the slow one.
    """
    if _is_py_none(raw):
        return loads("null")
    if _py_is_str(raw):
        var text = String(raw)
        try:
            return loads(text)
        except:
            return Value(text)
    return _py_to_value(raw)


def _index_fragments(doc: PythonObject) raises -> PythonObject:
    """Index a parsed document's fragment definitions by name."""
    var fragments = Python.dict()
    var fragment_defs = doc["fragments"]
    for fi in range(len(fragment_defs)):
        var fdef = fragment_defs[fi]
        _ = fragments.__setitem__(fdef["name"], value=fdef)
    return fragments


def _py_truthy(obj: PythonObject) raises -> Bool:
    """Python ``bool(obj)`` — ``None``/``False``/``0``/``""`` are falsey."""
    return external_call["PyObject_IsTrue", Int32](obj) > 0


def _resolve_variables(
    obj: PythonObject, variables: PythonObject,
) raises -> PythonObject:
    """Deep-copy *obj*, replacing ``{"__nova_var__": name}`` markers.

    The parser emits a marker dict for every ``$name`` reference; this
    pass substitutes the matching entry from *variables* (a Python
    dict), resolving a missing variable to ``None``.  Lists and dicts
    are rebuilt recursively.
    """
    if _py_is_list(obj):
        var out = Python.list()
        for i in range(len(obj)):
            _ = out.append(_resolve_variables(obj[i], variables))
        return out
    if _py_is_dict(obj):
        if py_dict_contains(obj, "__nova_var__"):
            return _py_get(
                variables, String(obj["__nova_var__"]), _py_none()
            )
        var out = Python.dict()
        var keys = _py_keys(obj)
        for i in range(len(keys)):
            var key = keys[i]
            _ = out.__setitem__(
                key, value=_resolve_variables(obj[key], variables)
            )
        return out
    return obj


def _py_is_none(obj: PythonObject) raises -> Bool:
    """True when *obj* is Python ``None``."""
    return external_call["Py_IsNone", Int32](obj) != 0


def _type_is_scalar(t: String) -> Bool:
    """True for the five built-in GraphQL scalar type names."""
    return (
        t == "String" or t == "Int" or t == "Float"
        or t == "Boolean" or t == "ID"
    )


def _directives_allow(
    node: PythonObject, context: PythonObject, custom: PythonObject,
) raises -> Bool:
    """Apply ``@skip`` / ``@include`` and registered custom directives.

    ``@skip(if: v)`` removes the node when *v* is truthy;
    ``@include(if: v)`` removes it when *v* is falsey.  A missing or
    non-boolean ``if`` argument is treated as falsey (a simplification
    of the spec's coercion/validation rules).

    *custom* is the schema's directive registry mapping a name to
    ``{"locations": [...], "handler": callable}``.  A custom directive's
    handler receives ``(args, context)`` — *args* already variable-
    resolved — and returns a truthy value to drop the annotated node.
    Handlers that raise keep the node (directive errors do not abort a
    query).
    """
    if not _py_is_dict(node) or not py_dict_contains(node, "directives"):
        return True
    var dirs = node["directives"]
    for i in range(len(dirs)):
        var d = dirs[i]
        var dname = String(d["name"])
        if dname == "skip":
            if _py_truthy(_py_get(d["args"], "if", _py_none())):
                return False
        elif dname == "include":
            if not _py_truthy(_py_get(d["args"], "if", _py_none())):
                return False
        elif py_dict_contains(custom, dname):
            var entry = custom[dname]
            var handler = entry["handler"]
            try:
                var drop = handler(
                    _py_get(d, "args", Python.dict()), context
                )
                if _py_truthy(drop):
                    return False
            except:
                pass  # a raising custom directive keeps the node
    return True


def _filter_directives(
    selections: PythonObject, context: PythonObject, custom: PythonObject,
) raises -> PythonObject:
    """Drop nodes excluded by directives (built-in + custom), recursively."""
    var out = Python.list()
    for i in range(len(selections)):
        var node = selections[i]
        if not _directives_allow(node, context, custom):
            continue
        if _py_is_dict(node) and py_dict_contains(node, "selections"):
            _ = node.__setitem__(
                "selections",
                value=_filter_directives(
                    node["selections"], context, custom
                ),
            )
        _ = out.append(node)
    return out


struct _ExecutionBudget(Copyable, ImplicitlyCopyable):
    var limits: GraphQLLimits
    var nodes: Int
    var planned_calls: Int
    var calls: Int

    def __init__(out self, limits: GraphQLLimits):
        self.limits = limits
        self.nodes = 0
        self.planned_calls = 0
        self.calls = 0

    def node(mut self, depth: Int) raises:
        if depth > self.limits.max_depth:
            raise Error("GraphQL expansion depth budget exceeded")
        if self.nodes >= self.limits.max_expanded_nodes:
            raise Error("GraphQL expanded node budget exceeded")
        self.nodes += 1

    def plan_call(mut self) raises:
        if self.planned_calls >= self.limits.max_resolver_calls:
            raise Error("GraphQL resolver call budget exceeded during preflight")
        self.planned_calls += 1

    def call(mut self) raises:
        if self.calls >= self.limits.max_resolver_calls:
            raise Error("GraphQL resolver call budget exceeded")
        self.calls += 1


def _budget_at(addr: Int) raises -> Pointer[_ExecutionBudget, MutUntrackedOrigin]:
    """Rebuild the per-execution budget pointer threaded through execution.

    The budget is a stack local of the execution entry point, and the
    recursion that spends it — fragment expansion, per-item filtering —
    passes its address rather than a copy so every layer sees one
    counter.  ``addr == 0`` means "no budget": callers that do not
    thread one keep the unmetered behaviour.
    """
    return Pointer[_ExecutionBudget, MutUntrackedOrigin](
        unsafe_from_address=addr
    )


def _budget_new(limits: GraphQLLimits) raises -> Int:
    """Allocate one per-execution budget and return its address.

    Heap-allocated on purpose: the budget is charged by recursion the
    execution entry point cannot see, and a stack local whose address is
    only ever carried as an ``Int`` gets its writes optimised away — the
    counters then silently never move.  Heap memory has no such alias
    story, so a charge is always a charge.
    """
    var p = unsafe_alloc[_ExecutionBudget](1)
    p.unsafe_write(_ExecutionBudget(limits))
    return Int(p.unsafe_bitcast[UInt8]())


def _budget_free(addr: Int) raises:
    """Release a budget allocated by :func:`_budget_new`."""
    if addr == 0:
        return
    var p = Pointer[_ExecutionBudget, MutUntrackedOrigin](
        unsafe_from_address=addr
    )
    p.unsafe_free()


def _budget_node(addr: Int, depth: Int) raises:
    """Charge one expanded selection node at *depth* — no-op when unmetered."""
    if addr == 0:
        return
    var budget = _budget_at(addr)
    budget[].node(depth)


def _budget_call(addr: Int) raises:
    """Charge one resolver / loader invocation — no-op when unmetered.

    Charged *before* the call, so a budget that is already spent costs
    no resolver side effect at all.
    """
    if addr == 0:
        return
    var budget = _budget_at(addr)
    budget[].call()


def _validate_input(variables: PythonObject, limits: GraphQLLimits, query_bytes: Int) raises:
    """Bound traversal before substitution, including cyclic Python values."""
    var pending = Python.list()
    _ = pending.append(variables)
    var depths = List[Int]()
    depths.append(0)
    var nodes = 0
    var total_bytes = query_bytes
    while len(depths) > 0:
        var depth = depths.pop()
        var obj = pending.pop()
        nodes += 1
        if nodes > limits.max_expanded_nodes:
            raise Error("GraphQL input node budget exceeded")
        if depth > limits.max_depth:
            raise Error("GraphQL input depth budget exceeded")
        if _py_is_dict(obj):
            var keys = _py_keys(obj)
            if len(keys) >= limits.max_expanded_nodes - nodes - len(depths):
                raise Error("GraphQL input node budget exceeded")
            for i in range(len(keys)):
                total_bytes += String(keys[i]).byte_length()
                _ = pending.append(obj[keys[i]])
                depths.append(depth + 1)
        elif _py_is_list(obj):
            if len(obj) > limits.max_expanded_nodes - nodes - len(depths):
                raise Error("GraphQL input node budget exceeded")
            for i in range(len(obj)):
                _ = pending.append(obj[i])
                depths.append(depth + 1)
        else:
            total_bytes += String(obj).byte_length()
        if total_bytes > limits.max_input_bytes:
            raise Error("GraphQL input byte budget exceeded")


# ── Type kind enum ──────────────────────────────────────────────────


def _is_root_type(tname: String) -> Bool:
    """Whether *tname* is one of the three implicit root types.

    ``query()`` / ``mutation()`` / ``subscription()`` attach fields to
    ``Query`` / ``Mutation`` / ``Subscription`` without a separate
    ``object_type`` call, so a fragment conditioned on a root
    (``... on Query``) is legal GraphQL even though the roots never
    appear in the ``types`` table.  Used only by the fragment
    type-condition checks — :meth:`_ctx_type_declares` keeps its own
    root handling, where the roots are *closed* for Query/Mutation and
    ``Subscription`` stays open.
    """
    return tname == "Query" or tname == "Mutation" or tname == "Subscription"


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



# ── Introspection types ─────────────────────────────────────────────

# Built-in __Schema introspection (simplified).
# Returns a dict with types, queryType, mutationType.


# ── Schema ──────────────────────────────────────────────────────────


struct GraphQLSchema(Copyable, ImplicitlyCopyable):
    """A GraphQL schema with types and resolver map."""

    var limits: GraphQLLimits
    var name: String
    var types: PythonObject           # dict: type_name → type_def
    var _query_fields: PythonObject   # dict: field_name → field def
    var _mutation_fields: PythonObject  # dict: field_name → field def
    var _subscription_fields: PythonObject  # dict: field_name → field def
    var _resolvers: PythonObject      # dict: type_name → dict: field_name → resolver_fn
    var _batch_loaders: PythonObject  # dict: type_name → dict: field_name → {key_field, loader}
    var _enum_defs: PythonObject      # dict: enum_name → values
    var _input_defs: PythonObject     # dict: input_name → fields
    var _custom_directives: PythonObject  # dict: name → {locations, handler}

    def __init__(out self, name: String = "", limits: GraphQLLimits = GraphQLLimits()) raises:
        limits.validate()
        self.limits = limits
        self.name = name
        self.types = Python.dict()
        self._query_fields = Python.dict()
        self._mutation_fields = Python.dict()
        self._subscription_fields = Python.dict()
        self._resolvers = Python.dict()
        self._batch_loaders = Python.dict()
        self._enum_defs = Python.dict()
        self._input_defs = Python.dict()
        self._custom_directives = Python.dict()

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
        and **returns the field's data as a JSON document in a String**
        (``None`` for null) — e.g. ``'{"name": "ada"}'`` or
        ``'[{"name": "ada"}]'``.  *args* is the dict of parsed field
        arguments, e.g. ``{"id": 7}``.

        A resolver that returns a Python dict / list / scalar still
        works (it is the 1.x shape) and is converted through Python
        ``json.dumps`` — same result, slower path.  See V2-14 in
        ``docs/plans/roadmap-v2.md``.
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
        when the document uses the ``mutation`` operation type.  The
        resolver contract is the one documented on :meth:`query`:
        return the data as a JSON document in a String.
        """
        var field = Python.dict()
        _ = field.__setitem__("name", value=PythonObject(name))
        _ = field.__setitem__("type", value=PythonObject(return_type))
        _ = field.__setitem__("description", value=PythonObject(""))
        _ = field.__setitem__("resolver", value=resolver)
        _ = self._mutation_fields.__setitem__(PythonObject(name), value=field)

    def subscription(
        mut self, name: String, return_type: String, poller: PythonObject,
    ) raises:
        """Register a subscription field with a poller.

        *poller* is a Python callable ``(args, context, cursor)`` that
        returns one poll batch as a Python dict::

            {"events": [{"event": "<name>", "data": {...}}, ...],
             "cursor": <opaque-or-None>}

        *cursor* is whatever the poller last returned and is fed back
        on the next poll (``None`` on the first call), so the poller
        can implement resumable incremental delivery.  Each event's
        ``data`` is emitted as the SSE frame payload verbatim (the
        subscription channel does not re-execute the selection set —
        pollers assemble their payloads themselves).  ``event`` falls
        back to the subscription field name when absent.

        Subscriptions run over the SSE channel mounted by
        :class:`nova.graphql.http.GraphQLHandler` (see
        :meth:`subscribe`); they are not executable through
        ``execute_operation``.
        """
        var field = Python.dict()
        _ = field.__setitem__("name", value=PythonObject(name))
        _ = field.__setitem__("type", value=PythonObject(return_type))
        _ = field.__setitem__("description", value=PythonObject(""))
        _ = field.__setitem__("resolver", value=poller)
        _ = self._subscription_fields.__setitem__(PythonObject(name), value=field)

    # ── Resolver registration ──────────────────────────────────────

    def resolver(
        mut self, type_name: String, field_name: String, resolver: PythonObject,
    ) raises:
        """Register a field resolver for a specific type.

        Field resolvers receive ``(args, source_value)`` — *args* is
        the dict of parsed field arguments and *source_value* is the
        value produced by the parent resolver (or the raw value from
        the parent data).  They are applied when a nested selection
        requests the field.

        Contract (same as :meth:`query`): **return the result as a JSON
        document in a String**; a Python object is still accepted and
        converted.  *source_value* arrives as Python objects either way
        — the resolver is Python, so this one boundary always crosses.
        """
        var type_resolvers = self._resolvers.get(PythonObject(type_name))
        if _py_is_none(type_resolvers):
            var new_dict = Python.dict()
            _ = new_dict.__setitem__(PythonObject(field_name), value=resolver)
            _ = self._resolvers.__setitem__(PythonObject(type_name), value=new_dict)
        else:
            _ = type_resolvers.__setitem__(PythonObject(field_name), value=resolver)

    def batch_loader(
        mut self,
        type_name: String,
        field_name: String,
        key_field: String,
        loader: PythonObject,
    ) raises:
        """Register a two-phase batch loader (DataLoader) for one field.

        Solves the N+1 problem for nested fields whose value is not
        produced by the parent resolver: when a layer of parent objects
        (a list returned by a parent field, or a single object) requests
        *field_name* but the individual parent dicts do not carry the
        field, the executor collects every parent's *key_field* value,
        deduplicates them into a key list, and calls *loader* exactly
        once with ``(keys, context)``.  *loader* returns a Python dict
        mapping each key to that parent's value for the field (the raw
        data the field resolver would otherwise return).  Values are
        then injected per parent and flow through the normal nested
        selection filtering (and any registered type-level resolver for
        the same field).

        *field_name* must already be declared on *type_name* via
        :meth:`object_type` (the schema needs it for validation and for
        resolving the nested return type).  A parent that already holds
        the field skips the batch.  A key that is missing from the
        loader result leaves the field absent for that parent, and a
        loader that raises is treated as "no values" for the whole
        batch (the field is dropped, like an unset field — matching how
        deep type-level resolver errors surface elsewhere in the
        executor).
        """
        var type_loaders = self._batch_loaders.get(PythonObject(type_name))
        var entry = Python.dict()
        _ = entry.__setitem__("key_field", value=PythonObject(key_field))
        _ = entry.__setitem__("loader", value=loader)
        if _py_is_none(type_loaders):
            var new_dict = Python.dict()
            _ = new_dict.__setitem__(PythonObject(field_name), value=entry)
            _ = self._batch_loaders.__setitem__(PythonObject(type_name), value=new_dict)
        else:
            _ = type_loaders.__setitem__(PythonObject(field_name), value=entry)

    # ── Custom directive registration ──────────────────────────────

    def directive(
        mut self, name: String, locations: PythonObject, handler: PythonObject,
    ) raises:
        """Register a custom directive with a runtime handler.

        *locations* is a Python list of strings naming the locations the
        directive may be applied to: ``"FIELD"`` (including root query /
        mutation fields), ``"FRAGMENT_SPREAD"`` or
        ``"INLINE_FRAGMENT"``.  An empty list allows any location.

        *handler* is a Python callable ``(args, context)``: it receives
        the directive's parsed arguments — with ``$variables`` already
        resolved from the request — plus the executor context, and
        returns a truthy value to drop the annotated node (a falsy value
        keeps it).  Applying a directive to a fragment spread or inline
        fragment gates the whole fragment, because spread directives are
        merged onto every expanded field.  ``@skip`` / ``@include`` stay
        built in; a directive name that is neither built-in nor
        registered is a validation error (``errors`` is returned and the
        query is not executed).
        """
        var entry = Python.dict()
        _ = entry.__setitem__("locations", value=locations)
        _ = entry.__setitem__("handler", value=handler)
        _ = self._custom_directives.__setitem__(
            PythonObject(name), value=entry
        )

    # ── Query execution ────────────────────────────────────────────

    def execute(mut self, query: String, context: PythonObject) raises -> PythonObject:
        """Execute a GraphQL document, using its first operation.

        ``context`` is passed to every resolver as the second argument.

        Returns a Python dict: ``{"data": ..., "errors": [...]}`` — the
        adapter over :meth:`execute_document`, which is the execution
        path itself.
        """
        return self.execute_operation(query, "", context)

    def execute_operation(
        mut self, query: String, operation_name: String, context: PythonObject,
    ) raises -> PythonObject:
        """Execute the (named) operation, returning Python objects.

        The engine runs in ``json.Value`` (:meth:`execute_document`);
        this is the Python-dict adapter kept for callers who hand the
        result to Python.  Everything below applies to both.
        """
        return _value_to_py(
            self.execute_document(query, operation_name, context)
        )

    def execute_document(
        mut self, query: String, operation_name: String, context: PythonObject,
    ) raises -> Value:
        """Own the per-execution budget around :meth:`_execute_document_inner`."""
        var addr = _budget_new(self.limits)
        var out = loads("null")
        try:
            out = self._execute_document_inner(
                query, operation_name, context, addr
            )
        except e:
            _budget_free(addr)
            raise Error(String(e))
        _budget_free(addr)
        return out^

    def _execute_document_inner(
        mut self, query: String, operation_name: String, context: PythonObject,
        budget_addr: Int = 0,
    ) raises -> Value:
        """Execute the (named) operation of a GraphQL document.

        When *operation_name* is empty the first operation is used.
        Supports nested selections, field arguments, variables (from
        ``context["variables"]``), named + inline fragments whose type
        conditions are honored against the enclosing object type, the
        built-in ``@skip`` / ``@include`` directives, and registered
        custom directives (see :meth:`directive`).  The selection tree
        is validated against the schema before execution; validation
        errors return ``data: null`` with ``errors``.  Queries and
        mutations look up their fields from separate maps.

        Returns the response envelope as a ``Value``: resolver data goes
        in as JSON (see :meth:`query` for the contract), so nothing on
        this path is serialized by Python.  Every error element is an
        object — ``{"message": ...}``, plus ``path`` when the failing
        field is known.
        """
        var errors = Python.list()
        var tokens = _tokenize(query, self.limits)
        var doc = _parse_document(tokens)
        var ops = doc["operations"]
        var fragments = _index_fragments(doc)
        var op = self._pick_operation(ops, operation_name, errors)
        if _is_py_none(op):
            return self._envelope_invalid(errors)

        var op_type = String(op["type"])
        if op_type == "subscription":
            return self._envelope_invalid_message(
                "Subscription operations run over the SSE channel"
                " (GraphQLSchema.subscribe / GraphQLHandler); they are"
                " not executable as one-shot requests"
            )
        var fields_map = self._query_fields
        if op_type == "mutation":
            fields_map = self._mutation_fields

        # 1. substitute $variables from context["variables"]
        # 2. statically collect the selection tree: expand fragment
        #    spreads / inline fragments whose type condition matches the
        #    enclosing object type (others are dropped wholesale), and
        #    validate fields, fragment targets, directive names and
        #    locations against the schema.  Validation errors
        #    short-circuit execution with a null data, per the spec.
        # 3. apply @skip / @include / registered custom directives
        var variables = Python.dict()
        if py_dict_contains(context, "variables"):
            variables = context["variables"]
        var root_type_name = "Query"
        if op_type == "mutation":
            root_type_name = "Mutation"
        var selections = _resolve_variables(op["selections"], variables)
        selections = self._collect_group(
            selections,
            root_type_name,
            fields_map,
            fragments,
            Python.import_module("builtins").set(),
            errors,
            budget_addr,
        )
        if len(errors) > 0:
            return self._envelope_invalid(errors)
        selections = _filter_directives(
            selections, context, self._custom_directives
        )

        var data = loads("{}")
        var out_errors = loads("[]")
        for i in range(len(selections)):
            var sel = selections[i]
            var field_name = String(sel["field"])
            if field_name == "__schema":
                data.set(
                    "__schema", _py_to_value(self._introspect_schema_data())
                )
                continue
            if field_name == "__typename":
                # Per the spec this is the *type* name of the enclosing
                # object — the root operation type (Query/Mutation),
                # not the schema's own metadata name.
                data.set("__typename", Value(root_type_name))
                continue
            var field_def = fields_map.get(PythonObject(field_name))
            if _py_is_none(field_def):
                var unknown = _gql_error_obj(
                    "Unknown field: " + field_name, field_name
                )
                out_errors.append(unknown)
                continue
            var raw_data = _py_none()
            try:
                var resolver_fn = field_def["resolver"]
                var args = sel["args"]
                _budget_call(budget_addr)
                raw_data = resolver_fn(args, context)
            except:
                var failed = _gql_error_obj(
                    "Resolver error for field: " + field_name, field_name
                )
                out_errors.append(failed)
                continue
            var return_type = String(field_def["type"])
            var filtered = self._filter_value(
                _resolver_value(raw_data),
                sel["selections"],
                return_type,
                context,
                budget_addr,
            )
            # The response key is the alias when one was given, else
            # the field name (same rule as the nested layers below).
            var out_key = field_name
            if py_dict_contains(sel, "alias"):
                var a = String(sel["alias"])
                if a.byte_length() > 0:
                    out_key = a
            data.set(out_key, filtered)

        var result = loads("{}")
        result.set("data", data)
        result.set("errors", out_errors)
        return result^

    def _envelope_invalid(self, str_errors: PythonObject) raises -> Value:
        """``{"data": null, "errors": [...]}`` — validation short-circuit."""
        var result = loads("{}")
        result.set("data", loads("null"))
        var errors = loads("[]")
        for i in range(len(str_errors)):
            var e = _gql_error_obj(String(str_errors[i]))
            errors.append(e)
        result.set("errors", errors)
        return result^

    def _envelope_invalid_message(self, message: String) raises -> Value:
        """``{"data": null, "errors": [{"message": ...}]}``."""
        var errors = Python.list()
        _ = errors.append(PythonObject(message))
        return self._envelope_invalid(errors)

    # ── Subscription preparation ────────────────────────────────────

    def subscribe(
        mut self,
        query: String,
        operation_name: String,
        context: PythonObject,
    ) raises -> PythonObject:
        """Own the per-execution budget around :meth:`_subscribe_inner`."""
        var addr = _budget_new(self.limits)
        var out = Python.dict()
        try:
            out = self._subscribe_inner(query, operation_name, context, addr)
        except e:
            _budget_free(addr)
            raise Error(String(e))
        _budget_free(addr)
        return out^

    def _subscribe_inner(
        mut self,
        query: String,
        operation_name: String,
        context: PythonObject,
        budget_addr: Int = 0,
    ) raises -> PythonObject:
        """Prepare a subscription operation for an SSE event stream.

        This is the subscription half of :meth:`execute_operation`.  It
        parses *query*, resolves the operation against the schema and
        returns one of three shapes (a Python dict):

        * ``{"kind": "ok", "field": ..., "return_type": ...,
          "poller": <callable>, "args": {...}}`` — the operation is a
          subscription; the caller opens a long-lived SSE stream and
          drives *poller* (see :meth:`subscription` for its contract).
          This shape already ran static collection against the
          subscription fields (type conditions, custom directives,
          variables, validation); it carries a single top-level field.
        * ``{"kind": "not_subscription", "type": "query"|"mutation"}``
          — route the document through :meth:`execute_operation`
          instead (the same HTTP endpoint serves all three kinds).
        * ``{"kind": "error", "errors": [...]}`` — validation failure
          (a `data: null` response, as with one-shot execution).

        Subscription channel rules, enforced here: the request must
        name its operation when the document holds more than one; the
        operation must be a subscription; and its (collected) top-level
        selection must be exactly one field.  Subscriptions are not
        executable through :meth:`execute_operation` — that path
        returns an error directing callers here.
        """
        var errors = Python.list()
        var tokens = _tokenize(query, self.limits)
        var doc = _parse_document(tokens)
        var ops = doc["operations"]
        var fragments = _index_fragments(doc)
        if operation_name == "" and len(ops) > 1:
            var multi = Python.dict()
            _ = multi.__setitem__("kind", value=PythonObject("error"))
            _ = multi.__setitem__(
                "errors",
                value=_py_error_list(
                    "Must provide operation name if query contains multiple"
                    " operations"
                ),
            )
            return multi
        var op = self._pick_operation(ops, operation_name, errors)
        if _is_py_none(op):
            var bad = Python.dict()
            _ = bad.__setitem__("kind", value=PythonObject("error"))
            _ = bad.__setitem__("errors", value=_py_errors(errors))
            return bad
        var op_type = String(op["type"])
        if op_type != "subscription":
            var other = Python.dict()
            _ = other.__setitem__("kind", value=PythonObject("not_subscription"))
            _ = other.__setitem__("type", value=op["type"])
            return other
        var variables = Python.dict()
        if py_dict_contains(context, "variables"):
            variables = context["variables"]
        var fields_map = self._subscription_fields
        var selections = _resolve_variables(op["selections"], variables)
        # Expansion is metered here too; the poller itself runs once per event
        # later, so it is deliberately *not* charged against this budget.
        selections = self._collect_group(
            selections,
            "Subscription",
            fields_map,
            fragments,
            Python.import_module("builtins").set(),
            errors,
            budget_addr,
        )
        if len(errors) > 0:
            var invalid = Python.dict()
            _ = invalid.__setitem__("kind", value=PythonObject("error"))
            _ = invalid.__setitem__("errors", value=_py_errors(errors))
            return invalid
        var custom = _py_get(context, "custom_directives", self._custom_directives)
        selections = _filter_directives(selections, context, custom)
        if len(selections) != 1:
            var multi_root = Python.dict()
            _ = multi_root.__setitem__("kind", value=PythonObject("error"))
            _ = multi_root.__setitem__(
                "errors",
                value=_py_error_list(
                    "Subscription must select exactly one top-level field"
                ),
            )
            return multi_root
        var sel = selections[0]
        var field_name = String(sel["field"])
        var field_def = _py_get(
            self._subscription_fields, field_name, _py_none()
        )
        if _is_py_none(field_def):
            var unknown = Python.dict()
            _ = unknown.__setitem__("kind", value=PythonObject("error"))
            _ = unknown.__setitem__(
                "errors",
                value=_py_error_list("Unknown field: " + field_name),
            )
            return unknown
        var prepared = Python.dict()
        _ = prepared.__setitem__("kind", value=PythonObject("ok"))
        _ = prepared.__setitem__("field", value=PythonObject(field_name))
        _ = prepared.__setitem__(
            "return_type", value=field_def["type"]
        )
        _ = prepared.__setitem__("poller", value=field_def["resolver"])
        _ = prepared.__setitem__("args", value=sel["args"])
        _ = prepared.__setitem__("selections", value=sel["selections"])
        return prepared

    # ── Internal helpers ────────────────────────────────────────────

    def _pick_operation(
        mut self,
        ops: PythonObject,
        operation_name: String,
        errors: PythonObject,
    ) raises -> PythonObject:
        """Pick the operation named *operation_name* (first when empty).

        Appends to *errors* and returns Python ``None`` when the
        document is empty or the name is unknown.
        """
        if len(ops) == 0:
            _ = errors.append(PythonObject("Empty query"))
            return _py_none()
        if operation_name != "":
            for i in range(len(ops)):
                var nm = _py_get(ops[i], "name", PythonObject(""))
                if String(nm) == operation_name:
                    return ops[i]
            _ = errors.append(
                PythonObject("Unknown operation: " + operation_name)
            )
            return _py_none()
        return ops[0]

    def _type_exists(mut self, tname: String) raises -> Bool:
        """True when *tname* is registered in the schema (any kind).

        Deliberately table-only: callers use it to decide whether a
        type carries *closed* field declarations (see
        :meth:`_ctx_type_declares`), and the roots are open there —
        ``Subscription`` has no entry in ``self.types`` and its fields
        must not be strictly validated.  Fragment type conditions get
        their root allowance from :func:`_is_root_type` instead.
        """
        return py_dict_contains(self.types, tname)


    def _ctx_type_declares(mut self, ctx_type: String) raises -> Bool:
        """Whether *ctx_type* carries a closed field declaration.

        The Query / Mutation roots and registered object types with a
        non-empty field list declare their fields strictly.  Open types
        — object types registered with an empty field list (used for
        pass-through data) and unregistered names — do not, so fields on
        them are not validated.
        """
        if ctx_type == "Query" or ctx_type == "Mutation":
            return True
        if not self._type_exists(ctx_type):
            return False
        var tdef = _py_get(self.types, ctx_type, _py_none())
        var fields = _py_get(tdef, "fields", _py_none())
        if fields is None or _py_is_none(fields):
            return False
        return len(fields) > 0


    def _ctx_field_def(
        mut self, ctx_type: String, root_map: PythonObject, fname: String,
    ) raises -> PythonObject:
        """The field definition dict for *fname* on *ctx_type*, else None.

        Query / Mutation roots resolve against *root_map* — the
        registered top-level field dicts, each carrying ``type``;
        object types scan their declared ``fields`` list.
        """
        if ctx_type == "Query" or ctx_type == "Mutation":
            return _py_get(root_map, fname, _py_none())
        var tdef = _py_get(self.types, ctx_type, _py_none())
        var fields = _py_get(tdef, "fields", Python.list())
        for i in range(len(fields)):
            var fdef = fields[i]
            if String(fdef["name"]) == fname:
                return fdef
        return _py_none()


    def _validate_directives_node(
        mut self, node: PythonObject, loc: String, errors: PythonObject,
    ) raises:
        """Check directive names and locations on one selection node.

        The built-in ``@skip`` / ``@include`` are always allowed.
        *loc* is ``FIELD``, ``FRAGMENT_SPREAD`` or ``INLINE_FRAGMENT``.
        """
        if not py_dict_contains(node, "directives"):
            return
        var dirs = node["directives"]
        for i in range(len(dirs)):
            var dname = String(dirs[i]["name"])
            if dname == "skip" or dname == "include":
                continue
            var entry = _py_get(self._custom_directives, dname, _py_none())
            if entry is None or _py_is_none(entry):
                _ = errors.append(PythonObject("Unknown directive: @" + dname))
                continue
            var locs = entry["locations"]
            var allowed = False
            if locs is not None and not _py_is_none(locs) and len(locs) == 0:
                allowed = True
            else:
                for j in range(len(locs)):
                    if String(locs[j]) == loc:
                        allowed = True
                        break
            if not allowed:
                _ = errors.append(PythonObject(
                    "Directive '@" + dname + "' is not allowed on '" + loc + "'"
                ))


    def _merge_node_directives(
        mut self, node: PythonObject, items: PythonObject,
    ) raises -> PythonObject:
        """Merge *node*'s directives onto each expanded dict in *items*."""
        var out = Python.list()
        for i in range(len(items)):
            var item = items[i]
            if _py_is_dict(item) and py_dict_contains(item, "directives") \
                and py_dict_contains(node, "directives"):
                # The spread's directives come first, then the item's own:
                # ``list(a) + list(b)`` without the two Python calls.
                var outer = node["directives"]
                var own = item["directives"]
                var merged = Python.list()
                for k in range(len(outer)):
                    _ = merged.append(outer[k])
                for k in range(len(own)):
                    _ = merged.append(own[k])
                _ = item.__setitem__("directives", value=merged)
            _ = out.append(item)
        return out


    def _collect_group(
        mut self,
        selections: PythonObject,
        ctx_type: String,
        root_map: PythonObject,
        fragments: PythonObject,
        active: PythonObject,
        errors: PythonObject,
        budget_addr: Int = 0,
        depth: Int = 1,
    ) raises -> PythonObject:
        """Expand + validate one selection group under object type *ctx_type*.

        *budget_addr* addresses the per-execution :struct:`_ExecutionBudget`
        (0 = unmetered).  Every node visited is charged against
        ``max_expanded_nodes`` / ``max_depth`` *while* it is expanded, so a
        fragment graph that expands to more nodes than the budget allows is
        rejected before any resolver runs — the cost of the expansion is
        bounded by the budget rather than paid first and checked after.

        Returns a Python list of pure field nodes (every fragment has
        been expanded or dropped):

        * Fragment spreads expand to the target fragment's selections
          when the fragment's type condition equals *ctx_type*; a
          different condition drops the spread wholesale (matching the
          spec's abstract-type semantics as far as this engine models
          them — interface/union implementation is not modeled, so a
          condition matches only the exact type).  Directives on the
          spread are merged onto every expanded field.
        * Inline ``... on T { ... }`` fragments behave the same way.
        * Fields are validated against the schema when the enclosing
          type declares its fields; scalar sub-selections, unknown
          fragments, unknown fragment types, unknown directive names
          and misplaced custom directives are appended to *errors*.
          Unknown fragments and directive names are not re-reported per
          use site — each distinct problem is reported once.
        """
        var out = Python.list()
        for i in range(len(selections)):
            var node = selections[i]
            _budget_node(budget_addr, depth)
            if not _py_is_dict(node):
                _ = out.append(node)
                continue
            if py_dict_contains(node, "spread"):
                var spread_name = String(node["spread"])
                self._validate_directives_node(
                    node, "FRAGMENT_SPREAD", errors
                )
                var reentered = external_call["PySet_Contains", Int32](
                    active, PythonObject(spread_name)
                ) != 0
                if reentered:
                    continue  # cyclic fragment guard
                var frag = _py_get(fragments, spread_name, _py_none())
                if frag is None or _py_is_none(frag):
                    _ = errors.append(PythonObject(
                        "Unknown fragment: " + spread_name
                    ))
                    continue
                var frag_type = String(frag["type"])
                if not self._type_exists(frag_type) and not _is_root_type(
                    frag_type
                ):
                    _ = errors.append(PythonObject(
                        "Unknown fragment type: " + frag_type
                    ))
                    continue
                if frag_type != ctx_type:
                    continue  # type condition does not match here
                _ = active.add(PythonObject(spread_name))
                var expanded = self._collect_group(
                    frag["selections"],
                    frag_type,
                    root_map,
                    fragments,
                    active,
                    errors,
                    budget_addr,
                    depth + 1,
                )
                _ = active.discard(PythonObject(spread_name))
                var merged = self._merge_node_directives(node, expanded)
                for j in range(len(merged)):
                    _ = out.append(merged[j])
                continue
            if py_dict_contains(node, "inline_on"):
                self._validate_directives_node(
                    node, "INLINE_FRAGMENT", errors
                )
                var cond_type = String(node["inline_on"])
                if not self._type_exists(cond_type) and not _is_root_type(
                    cond_type
                ):
                    _ = errors.append(PythonObject(
                        "Unknown fragment type: " + cond_type
                    ))
                    continue
                if cond_type != ctx_type:
                    continue  # inline condition does not match here
                var expanded = self._collect_group(
                    node["selections"],
                    cond_type,
                    root_map,
                    fragments,
                    active,
                    errors,
                    budget_addr,
                    depth + 1,
                )
                var merged = self._merge_node_directives(node, expanded)
                for j in range(len(merged)):
                    _ = out.append(merged[j])
                continue
            # Field node.
            var fname = String(node["field"])
            if fname == "__typename" or fname == "__schema":
                _ = out.append(node)
                continue
            var fdef = _py_none()
            if self._ctx_type_declares(ctx_type):
                var fd = self._ctx_field_def(ctx_type, root_map, fname)
                if fd is None or _py_is_none(fd):
                    _ = errors.append(PythonObject(
                        "Unknown field: " + fname
                    ))
                    continue
                fdef = fd
            self._validate_directives_node(node, "FIELD", errors)
            if py_dict_contains(node, "selections") and len(node["selections"]) > 0:
                var child_ctx = ""
                if fdef is not None and not _py_is_none(fdef):
                    child_ctx = self._base_type_name(String(fdef["type"]))
                if child_ctx != "" and _type_is_scalar(child_ctx):
                    _ = errors.append(PythonObject(
                        "Field '" + fname + "' of scalar type '" + child_ctx
                        + "' cannot have sub-selections"
                    ))
                else:
                    var sub = self._collect_group(
                        node["selections"],
                        child_ctx,
                        root_map,
                        fragments,
                        active,
                        errors,
                        budget_addr,
                        depth + 1,
                    )
                    _ = node.__setitem__("selections", value=sub)
            _ = out.append(node)
        return out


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
        var tdef = self.types.get(PythonObject(parent_type))
        if _py_is_none(tdef):
            return ""
        var fields = tdef.get(PythonObject("fields"), PythonObject(None))
        if _py_is_none(fields):
            return ""
        for i in range(len(fields)):
            var f = fields[i]
            if String(f["name"]) == field_name:
                return String(f["type"])
        return ""

    def _resolve_layer_batch(
        mut self,
        items: Value,
        selection: PythonObject,
        type_name: String,
        context: PythonObject,
        budget_addr: Int = 0,
    ) raises -> Value:
        """Two-phase batch resolution for one object layer.

        Collects every requested field on *type_name* that has a
        registered batch loader (see :meth:`batch_loader`) but is absent
        from the parent objects, deduplicates their *key_field* values
        into one key list, calls the loader once with ``(keys,
        context)``, and returns ``{field_name: {key: value}}`` for later
        per-parent injection by :meth:`_filter_item`.  A loader that
        raises resolves to an empty mapping for that field (the field is
        dropped for the whole layer, matching deep resolver-error
        behaviour); a key missing from the result leaves the field
        absent for that parent.

        The loader is Python, so the keys it is handed and the mapping
        it returns cross the boundary once per field — the same
        round trip a field resolver pays.
        """
        var batch = loads("{}")
        var loader_map = self._batch_loaders.get(PythonObject(type_name))
        if _py_is_none(loader_map):
            return batch^
        for j in range(len(selection)):
            var node = selection[j]
            var fname = String(node["field"])
            var entry = loader_map.get(PythonObject(fname))
            if _py_is_none(entry):
                continue
            var key_field = String(entry["key_field"])
            var loader = entry["loader"]
            var keys = Python.list()
            var seen = Python.import_module("builtins").set()
            for i in range(items.array_count()):
                var item = items[i]
                if _value_has_key(item, fname):
                    continue  # parent already carries the field
                if not _value_has_key(item, key_field):
                    continue
                var key = _value_to_py(item[key_field])
                if external_call["PySet_Contains", Int32](seen, key) == 0:
                    _ = seen.add(key)
                    _ = keys.append(key)
            if len(keys) == 0:
                continue
            var values = Python.dict()
            try:
                _budget_call(budget_addr)
                values = loader(keys, context)
            except e:
                # Documented drop (docstring: matches deep
                # resolver-error behaviour) — but a client could not
                # tell "loader crashed" from "no data" without this.
                Python.import_module("sys").stderr.write(
                    "nova.graphql: batch loader failed for field '"
                    + fname
                    + "' ("
                    + String(e)
                    + ")\n"
                )
                continue
            if not _py_is_dict(values):
                continue  # loader must return a dict; treat as no batch
            batch.set(fname, _py_to_value(values))
        return batch^

    def _filter_item(
        mut self,
        item: Value,
        selection: PythonObject,
        type_name: String,
        batch: Value,
        context: PythonObject,
        budget_addr: Int = 0,
    ) raises -> Value:
        """Filter one object against a nested selection, applying type resolvers.

        When a requested field is absent from the parent object and the
        layer batch map (:meth:`_resolve_layer_batch`) carries it, the
        field is resolved per-parent from the batch results before the
        regular resolver / sub-selection pipeline runs.
        """
        var out = loads("{}")
        for j in range(len(selection)):
            var node = selection[j]
            var fname = String(node["field"])
            var sub = node["selections"]
            var val = _value_member(item, fname)
            if _gql_is_null(val):
                # Batch loader fallback: field absent from the parent
                # value but resolved layer-wide in phase one.
                var loader_map = self._batch_loaders.get(
                    PythonObject(type_name)
                )
                var resolved = False
                if not _py_is_none(loader_map):
                    var entry = loader_map.get(PythonObject(fname))
                    if not _py_is_none(entry):
                        var key_field = String(entry["key_field"])
                        if _value_has_key(item, key_field):
                            var key = String(_value_to_py(item[key_field]))
                            var layer = _value_member(batch, fname)
                            if _value_has_key(layer, key):
                                val = layer[key].copy()
                                resolved = True
                if not resolved:
                    continue
            # Apply a registered type-level resolver (args, source_value);
            # nested field arguments now reach the resolver.  The resolver
            # is Python, so its argument and its result cross once.
            var tr = self._resolvers.get(PythonObject(type_name))
            if not _py_is_none(tr):
                var res_fn = tr.get(PythonObject(fname))
                if not _py_is_none(res_fn):
                    var node_args = _py_get(node, "args", Python.dict())
                    _budget_call(budget_addr)
                    val = _resolver_value(res_fn(node_args, _value_to_py(val)))
            if len(sub) > 0:
                var child_type = self._field_type_name(type_name, fname)
                val = self._filter_value(
                    val, sub, child_type, context, budget_addr
                )
            # The response key is the alias when one was given, else
            # the field name -- per the spec, two aliases of one field
            # are two entries, and an aliased field must not appear
            # under its own name.
            var out_key = fname
            if py_dict_contains(node, "alias"):
                var a = String(node["alias"])
                if a.byte_length() > 0:
                    out_key = a
            out.set(out_key, val)
        return out^

    def _filter_value(
        mut self,
        data: Value,
        selection: PythonObject,
        type_name: String,
        context: PythonObject,
        budget_addr: Int = 0,
    ) raises -> Value:
        """Recursively filter *data* down to the requested fields.

        *selection* is a list of parsed field nodes ``{field, args,
        selections}``; nested nodes trigger recursive filtering and
        registered type resolvers are applied along the way.  Each
        object layer first runs :meth:`_resolve_layer_batch` so batch
        loaders execute exactly once per layer (two-phase execution).

        *data* is a ``Value`` (V2-14): resolver output arrives as JSON
        and leaves as JSON, so a field's data is never re-serialized by
        Python on its way into the envelope.
        """
        if _gql_is_null(data):
            return data.copy()
        if len(selection) == 0:
            return data.copy()
        var base = self._base_type_name(type_name)
        if data.is_array():
            var batch = self._resolve_layer_batch(
                data, selection, base, context, budget_addr
            )
            var out = loads("[]")
            for i in range(data.array_count()):
                out.append(
                    self._filter_item(
                        data[i], selection, base, batch, context, budget_addr
                    )
                )
            return out^
        # The single-object path still runs the layer once — with the object
        # wrapped as a one-item list — so batch loaders see the same shape.
        var single = loads("[]")
        single.append(data.copy())
        var batch_single = self._resolve_layer_batch(
            single, selection, base, context, budget_addr
        )
        return self._filter_item(
            data, selection, base, batch_single, context, budget_addr
        )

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
        var keys = _py_keys(self.types)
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

        # subscriptionType — present only when subscriptions are registered.
        # An empty root here would advertise an operation the server cannot
        # execute; ``null``/absent is the protocol-correct answer.
        if len(self._subscription_fields) > 0:
            var subscription_type = Python.dict()
            _ = subscription_type.__setitem__(
                "name", value=PythonObject("Subscription")
            )
            _ = subscription_type.__setitem__(
                "fields", value=self._subscription_fields
            )
            _ = schema.__setitem__("subscriptionType", value=subscription_type)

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
        """Generate a simplified GraphQL SDL representation.

        Includes the ``Subscription`` root and type when subscriptions are
        registered.  Subscriptions run over the SSE channel
        (:meth:`subscribe`), not through ``execute_operation``, so this is
        the *only* place a client (GraphiQL's docs pane, an SDL consumer)
        can learn they exist — omitting them made the feature invisible
        while it was fully implemented.
        """
        var sdl = "schema {\n  query: Query\n"
        var has_mutation = len(self._mutation_fields) > 0
        if has_mutation:
            sdl += "  mutation: Mutation\n"
        var has_subscription = len(self._subscription_fields) > 0
        if has_subscription:
            sdl += "  subscription: Subscription\n"
        sdl += "}\n\n"

        var keys = _py_keys(self.types)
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
        var qkeys = _py_keys(self._query_fields)
        for i in range(len(qkeys)):
            var f = self._query_fields[qkeys[i]]
            var fname = String(f["name"])
            var ftname = String(f["type"])
            sdl += "  " + fname + ": " + ftname + "\n"
        sdl += "}"

        # Mutation type
        if has_mutation:
            sdl += "\n\ntype Mutation {\n"
            var mkeys = _py_keys(self._mutation_fields)
            for i in range(len(mkeys)):
                var f = self._mutation_fields[mkeys[i]]
                var fname = String(f["name"])
                var ftname = String(f["type"])
                sdl += "  " + fname + ": " + ftname + "\n"
            sdl += "}"

        # Subscription type
        if has_subscription:
            sdl += "\n\ntype Subscription {\n"
            var skeys = _py_keys(self._subscription_fields)
            for i in range(len(skeys)):
                var f = self._subscription_fields[skeys[i]]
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
        _ = st.__setitem__("subscription_fields", value=self._subscription_fields)
        _ = st.__setitem__("resolvers", value=self._resolvers)
        _ = st.__setitem__("batch_loaders", value=self._batch_loaders)
        _ = st.__setitem__("enum_defs", value=self._enum_defs)
        _ = st.__setitem__("input_defs", value=self._input_defs)
        _ = st.__setitem__("custom_directives", value=self._custom_directives)
        return st

    @staticmethod
    def from_state(st: PythonObject) raises -> GraphQLSchema:
        """Rebuild a schema from an ``export_state()`` snapshot."""
        var schema = GraphQLSchema(String(st["name"]))
        schema.types = st["types"]
        schema._query_fields = st["query_fields"]
        schema._mutation_fields = st["mutation_fields"]
        schema._subscription_fields = _py_get(
            st, "subscription_fields", schema._subscription_fields
        )
        schema._resolvers = st["resolvers"]
        schema._batch_loaders = _py_get(st, "batch_loaders", schema._batch_loaders)
        schema._enum_defs = st["enum_defs"]
        schema._input_defs = st["input_defs"]
        schema._custom_directives = _py_get(
            st, "custom_directives", schema._custom_directives
        )
        return schema^
