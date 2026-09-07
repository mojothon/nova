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

from std.python import Python, PythonObject

from nova.graphql.parser import (
    _parse_document,
    _tokenize,
)


# ── Execution helpers (module-level) ─────────────────────────────────


def _py_is_list(obj: PythonObject) raises -> Bool:
    """True when *obj* is a Python list."""
    var isl = Python.evaluate("lambda x: int(isinstance(x, list))")
    return Int(py=Python.int(isl(obj))) != 0


def _py_is_dict(obj: PythonObject) raises -> Bool:
    """True when *obj* is a Python dict."""
    var isd = Python.evaluate("lambda x: int(isinstance(x, dict))")
    return Int(py=Python.int(isd(obj))) != 0


def _py_keys(obj: PythonObject) raises -> PythonObject:
    """The keys of a Python dict, as a Python list."""
    return Python.evaluate("lambda d: list(d.keys())")(obj)


def _py_contains(obj: PythonObject, key: String) raises -> Bool:
    """True when dict *obj* has key *key*."""
    var has = Python.evaluate("lambda d, k: int(k in d)")
    return Int(py=Python.int(has(obj, PythonObject(key)))) != 0


def _py_get(obj: PythonObject, key: String, default: PythonObject) raises -> PythonObject:
    """``dict.get()`` over Python interop."""
    var get = Python.evaluate("lambda d, k, dv: d.get(k, dv)")
    return get(obj, PythonObject(key), default)


def _py_none() raises -> PythonObject:
    """A Python ``None`` object."""
    return Python.evaluate("lambda: None")()


def _is_py_none(obj: PythonObject) raises -> Bool:
    """True when *obj* is Python ``None``."""
    var isn = Python.evaluate("lambda x: int(x is None)")
    return Int(py=Python.int(isn(obj))) != 0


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
    var t = Python.evaluate("lambda x: int(bool(x))")
    return Int(py=Python.int(t(obj))) != 0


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
        if _py_contains(obj, "__nova_var__"):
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
    var is_n = Python.evaluate("lambda o: int(o is None)")
    return Int(py=Python.int(is_n(obj))) != 0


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
    if not _py_is_dict(node) or not _py_contains(node, "directives"):
        return True
    var has = Python.evaluate("lambda d, k: int(k in d)")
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
        elif Int(py=Python.int(
            has(custom, PythonObject(dname))
        )) != 0:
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
        if _py_is_dict(node) and _py_contains(node, "selections"):
            _ = node.__setitem__(
                "selections",
                value=_filter_directives(
                    node["selections"], context, custom
                ),
            )
        _ = out.append(node)
    return out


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



# ── Introspection types ─────────────────────────────────────────────

# Built-in __Schema introspection (simplified).
# Returns a dict with types, queryType, mutationType.


# ── Schema ──────────────────────────────────────────────────────────


struct GraphQLSchema(Copyable, ImplicitlyCopyable):
    """A GraphQL schema with types and resolver map."""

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

    def __init__(out self, name: String = "") raises:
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
        var get = Python.evaluate("lambda d,k: d.get(k)")
        var type_loaders = get(self._batch_loaders, PythonObject(type_name))
        var entry = Python.dict()
        _ = entry.__setitem__("key_field", value=PythonObject(key_field))
        _ = entry.__setitem__("loader", value=loader)
        if type_loaders is None or Int(py=Python.int(
            Python.evaluate("lambda o: int(o is None)")(type_loaders)
        )) != 0:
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

        Returns a Python dict: ``{"data": ..., "errors": [...]}``.
        """
        return self.execute_operation(query, "", context)

    def execute_operation(
        mut self, query: String, operation_name: String, context: PythonObject,
    ) raises -> PythonObject:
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
        """
        var errors = Python.list()
        var tokens = _tokenize(query)
        var doc = _parse_document(tokens)
        var ops = doc["operations"]
        var fragments = _index_fragments(doc)
        var op = self._pick_operation(ops, operation_name, errors)
        if _is_py_none(op):
            var invalid = Python.dict()
            _ = invalid.__setitem__("data", value=_py_none())
            _ = invalid.__setitem__("errors", value=errors)
            return invalid

        var op_type = String(op["type"])
        if op_type == "subscription":
            var sub_only = Python.dict()
            _ = sub_only.__setitem__("data", value=_py_none())
            var e_list = Python.list()
            _ = e_list.append(
                PythonObject(
                    "Subscription operations run over the SSE channel"
                    " (GraphQLSchema.subscribe / GraphQLHandler); they are"
                    " not executable as one-shot requests"
                )
            )
            _ = sub_only.__setitem__("errors", value=e_list)
            return sub_only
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
        var ctx_has_vars = Python.evaluate("lambda d: int('variables' in d)")(
            context
        )
        if Int(py=Python.int(ctx_has_vars)) != 0:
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
            Python.evaluate("lambda: set()")(),
            errors,
        )
        if len(errors) > 0:
            var invalid = Python.dict()
            _ = invalid.__setitem__(
                "data", value=Python.evaluate("lambda: None")()
            )
            _ = invalid.__setitem__("errors", value=errors)
            return invalid
        selections = _filter_directives(
            selections, context, self._custom_directives
        )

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
            var filtered = self._filter_data(
                raw_data, sel["selections"], return_type, context
            )
            _ = data.__setitem__(PythonObject(field_name), value=filtered)

        var result = Python.dict()
        _ = result.__setitem__("data", value=data)
        _ = result.__setitem__("errors", value=errors)
        return result

    # ── Subscription preparation ────────────────────────────────────

    def subscribe(
        mut self,
        query: String,
        operation_name: String,
        context: PythonObject,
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
        var tokens = _tokenize(query)
        var doc = _parse_document(tokens)
        var ops = doc["operations"]
        var fragments = _index_fragments(doc)
        if operation_name == "" and len(ops) > 1:
            _ = errors.append(
                PythonObject(
                    "Must provide operation name if query contains multiple"
                    " operations"
                )
            )
            var multi = Python.dict()
            _ = multi.__setitem__("kind", value=PythonObject("error"))
            _ = multi.__setitem__("errors", value=errors)
            return multi
        var op = self._pick_operation(ops, operation_name, errors)
        if _is_py_none(op):
            var bad = Python.dict()
            _ = bad.__setitem__("kind", value=PythonObject("error"))
            _ = bad.__setitem__("errors", value=errors)
            return bad
        var op_type = String(op["type"])
        if op_type != "subscription":
            var other = Python.dict()
            _ = other.__setitem__("kind", value=PythonObject("not_subscription"))
            _ = other.__setitem__("type", value=op["type"])
            return other
        var variables = Python.evaluate("lambda: {}")()
        if _py_contains(context, "variables"):
            variables = context["variables"]
        var fields_map = self._subscription_fields
        var selections = _resolve_variables(op["selections"], variables)
        selections = self._collect_group(
            selections,
            "Subscription",
            fields_map,
            fragments,
            Python.evaluate("lambda: set()")(),
            errors,
        )
        if len(errors) > 0:
            var invalid = Python.dict()
            _ = invalid.__setitem__("kind", value=PythonObject("error"))
            _ = invalid.__setitem__("errors", value=errors)
            return invalid
        var custom = _py_get(context, "custom_directives", self._custom_directives)
        selections = _filter_directives(selections, context, custom)
        if len(selections) != 1:
            var multi_root = Python.dict()
            _ = multi_root.__setitem__("kind", value=PythonObject("error"))
            var mf_errors = Python.list()
            _ = mf_errors.append(
                PythonObject(
                    "Subscription must select exactly one top-level field"
                )
            )
            _ = multi_root.__setitem__("errors", value=mf_errors)
            return multi_root
        var sel = selections[0]
        var field_name = String(sel["field"])
        var field_def = _py_get(
            self._subscription_fields, field_name, _py_none()
        )
        if _is_py_none(field_def):
            var unknown = Python.dict()
            _ = unknown.__setitem__("kind", value=PythonObject("error"))
            var uf_errors = Python.list()
            _ = uf_errors.append(PythonObject("Unknown field: " + field_name))
            _ = unknown.__setitem__("errors", value=uf_errors)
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
        """True when *tname* is registered in the schema (any kind)."""
        var has = Python.evaluate("lambda d, k: int(k in d)")
        return Int(py=Python.int(has(self.types, PythonObject(tname)))) != 0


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
        if not _py_contains(node, "directives"):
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
        var concat = Python.evaluate("lambda a, b: list(a) + list(b)")
        var out = Python.list()
        for i in range(len(items)):
            var item = items[i]
            if _py_is_dict(item) and _py_contains(item, "directives") \
                and _py_contains(node, "directives"):
                var own = item["directives"]
                var merged = concat(node["directives"], own)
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
    ) raises -> PythonObject:
        """Expand + validate one selection group under object type *ctx_type*.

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
        var add = Python.evaluate("lambda s, n: s.add(n)")
        var discard = Python.evaluate("lambda s, n: s.discard(n)")
        var in_active = Python.evaluate("lambda s, n: int(n in s)")
        for i in range(len(selections)):
            var node = selections[i]
            if not _py_is_dict(node):
                _ = out.append(node)
                continue
            if _py_contains(node, "spread"):
                var spread_name = String(node["spread"])
                self._validate_directives_node(
                    node, "FRAGMENT_SPREAD", errors
                )
                var reentered = Int(py=Python.int(
                    in_active(active, PythonObject(spread_name))
                )) != 0
                if reentered:
                    continue  # cyclic fragment guard
                var frag = _py_get(fragments, spread_name, _py_none())
                if frag is None or _py_is_none(frag):
                    _ = errors.append(PythonObject(
                        "Unknown fragment: " + spread_name
                    ))
                    continue
                var frag_type = String(frag["type"])
                if not self._type_exists(frag_type):
                    _ = errors.append(PythonObject(
                        "Unknown fragment type: " + frag_type
                    ))
                    continue
                if frag_type != ctx_type:
                    continue  # type condition does not match here
                _ = add(active, PythonObject(spread_name))
                var expanded = self._collect_group(
                    frag["selections"],
                    frag_type,
                    root_map,
                    fragments,
                    active,
                    errors,
                )
                _ = discard(active, PythonObject(spread_name))
                var merged = self._merge_node_directives(node, expanded)
                for j in range(len(merged)):
                    _ = out.append(merged[j])
                continue
            if _py_contains(node, "inline_on"):
                self._validate_directives_node(
                    node, "INLINE_FRAGMENT", errors
                )
                var cond_type = String(node["inline_on"])
                if not self._type_exists(cond_type):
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
            if _py_contains(node, "selections") and len(node["selections"]) > 0:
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

    def _resolve_layer_batch(
        mut self,
        items: PythonObject,
        selection: PythonObject,
        type_name: String,
        context: PythonObject,
    ) raises -> PythonObject:
        """Two-phase batch resolution for one object layer.

        Collects every requested field on *type_name* that has a
        registered batch loader (see :meth:`batch_loader`) but is absent
        from the parent objects, deduplicates their *key_field* values
        into one key list, calls the loader once with ``(keys,
        context)``, and returns a mapping ``{field_name: {key: value}}``
        for later per-parent injection by :meth:`_filter_item`.  A
        loader that raises resolves to an empty mapping for that field
        (the field is dropped for the whole layer, matching deep
        resolver-error behaviour); a key missing from the result leaves
        the field absent for that parent.
        """
        var batch = Python.dict()
        var get = Python.evaluate("lambda d,k: d.get(k)")
        var loader_map = get(self._batch_loaders, PythonObject(type_name))
        if loader_map is None or Int(py=Python.int(
            Python.evaluate("lambda o: int(o is None)")(loader_map)
        )) != 0:
            return batch
        for j in range(len(selection)):
            var node = selection[j]
            var fname = String(node["field"])
            var entry = get(loader_map, PythonObject(fname))
            if entry is None or Int(py=Python.int(
                Python.evaluate("lambda o: int(o is None)")(entry)
            )) != 0:
                continue
            var key_field = String(entry["key_field"])
            var loader = entry["loader"]
            var keys = Python.list()
            var seen = Python.evaluate("lambda: set()")()
            for i in range(len(items)):
                var item = items[i]
                var present = get(item, PythonObject(fname))
                if present is not None and Int(py=Python.int(
                    Python.evaluate("lambda o: int(o is None)")(present)
                )) == 0:
                    continue  # parent already carries the field
                var key = get(item, PythonObject(key_field))
                if key is None or Int(py=Python.int(
                    Python.evaluate("lambda o: int(o is None)")(key)
                )) != 0:
                    continue
                if Int(py=Python.int(seen.__contains__(key))) == 0:
                    _ = seen.add(key)
                    _ = keys.append(key)
            if len(keys) == 0:
                continue
            var values = Python.dict()
            try:
                values = loader(keys, context)
            except:
                continue  # whole-batch failure drops the field
            if not (values is not None and Int(py=Python.int(
                Python.evaluate("lambda o: int(isinstance(o, dict))")(values)
            )) != 0):
                continue  # loader must return a dict; treat as no batch
            _ = batch.__setitem__(PythonObject(fname), value=values)
        return batch

    def _filter_item(
        mut self,
        item: PythonObject,
        selection: PythonObject,
        type_name: String,
        batch: PythonObject,
        context: PythonObject,
    ) raises -> PythonObject:
        """Filter one object against a nested selection, applying type resolvers.

        When a requested field is absent from the parent object and the
        layer batch map (:meth:`_resolve_layer_batch`) carries it, the
        field is resolved per-parent from the batch results before the
        regular resolver / sub-selection pipeline runs.
        """
        var out = Python.dict()
        var get = Python.evaluate("lambda d,k: d.get(k)")
        var contains = Python.evaluate("lambda d, k: int(k in d)")
        for j in range(len(selection)):
            var node = selection[j]
            var fname = String(node["field"])
            var sub = node["selections"]
            var val = get(item, PythonObject(fname))
            if val is None or Int(py=Python.int(
                Python.evaluate("lambda o: int(o is None)")(val)
            )) != 0:
                # Batch loader fallback: field absent from the parent
                # value but resolved layer-wide in phase one.
                var loader_map = get(self._batch_loaders, PythonObject(type_name))
                if loader_map is not None and Int(py=Python.int(
                    Python.evaluate("lambda o: int(o is None)")(loader_map)
                )) == 0:
                    var entry = get(loader_map, PythonObject(fname))
                    if entry is not None and Int(py=Python.int(
                        Python.evaluate("lambda o: int(o is None)")(entry)
                    )) == 0:
                        var key_field = String(entry["key_field"])
                        var key = get(item, PythonObject(key_field))
                        var layer_values = get(batch, PythonObject(fname))
                        if key is not None and layer_values is not None and Int(
                            py=Python.int(
                                Python.evaluate("lambda o: int(o is None)")(key)
                            )
                        ) == 0 and Int(py=Python.int(contains(layer_values, key))) != 0:
                            val = get(layer_values, key)
                        else:
                            continue
                if val is None or Int(py=Python.int(
                    Python.evaluate("lambda o: int(o is None)")(val)
                )) != 0:
                    continue
            # Apply a registered type-level resolver (args, source_value);
            # nested field arguments now reach the resolver.
            var tr = get(self._resolvers, PythonObject(type_name))
            if tr is not None and Int(py=Python.int(
                Python.evaluate("lambda o: int(o is None)")(tr)
            )) == 0:
                var res_fn = get(tr, PythonObject(fname))
                if res_fn is not None and Int(py=Python.int(
                    Python.evaluate("lambda o: int(o is None)")(res_fn)
                )) == 0:
                    var node_args = _py_get(node, "args", Python.dict())
                    val = res_fn(node_args, val)
            if len(sub) > 0:
                var child_type = self._field_type_name(type_name, fname)
                val = self._filter_data(val, sub, child_type, context)
            _ = out.__setitem__(PythonObject(fname), value=val)
        return out

    def _filter_data(
        mut self,
        data: PythonObject,
        selection: PythonObject,
        type_name: String,
        context: PythonObject,
    ) raises -> PythonObject:
        """Recursively filter data to only include requested fields.

        *selection* is a list of parsed field nodes ``{field, args,
        selections}``; nested nodes trigger recursive filtering and
        registered type resolvers are applied along the way.  Each
        object layer first runs :meth:`_resolve_layer_batch` so batch
        loaders execute exactly once per layer (two-phase execution).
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
            var batch = self._resolve_layer_batch(
                data, selection, base, context
            )
            var out = Python.list()
            for i in range(len(data)):
                _ = out.append(
                    self._filter_item(data[i], selection, base, batch, context)
                )
            return out
        var single = Python.evaluate("lambda d: [d]")(data)
        var batch_single = self._resolve_layer_batch(
            single, selection, base, context
        )
        return self._filter_item(data, selection, base, batch_single, context)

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
