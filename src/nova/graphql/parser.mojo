# ── GraphQL — document tokenizer + recursive-descent parser ─────────
# Pure-Mojo tokenizer and parser for GraphQL documents.
# Split out of ``types.mojo`` (architecture debt #4: god-file cleanup).
# ``types.mojo`` (the ``GraphQLSchema`` engine) is the sole consumer;
# this module never imports back into it.

from std.python import Python, PythonObject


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


def _punct(c: Int) -> String:
    """The single-character punctuation token for *c*, or ``""``.

    Kept in Mojo on purpose: the tokenizer consults this table once per
    non-whitespace byte, so routing it through a compile-at-runtime call cost a
    full compile+call per character (~28 µs measured — milliseconds per
    document).  Do not route this back through Python: unlike a per-request
    call, this cost scales with document length.
    """
    if c == 123:
        return "{"
    if c == 125:
        return "}"
    if c == 40:
        return "("
    if c == 41:
        return ")"
    if c == 58:
        return ":"
    if c == 44:
        return ","
    if c == 91:
        return "["
    if c == 93:
        return "]"
    if c == 33:
        return "!"
    if c == 64:
        return "@"
    if c == 36:
        return "$"
    if c == 46:
        return "."
    return ""


struct GraphQLLimits(Copyable, ImplicitlyCopyable):
    """Finite per-request budgets; all limits must be positive."""
    var max_input_bytes: Int
    var max_tokens: Int
    var max_depth: Int
    var max_expanded_nodes: Int
    var max_resolver_calls: Int

    def __init__(
        out self, max_input_bytes: Int = 262144, max_tokens: Int = 32768,
        max_depth: Int = 64, max_expanded_nodes: Int = 10000,
        max_resolver_calls: Int = 10000,
    ):
        self.max_input_bytes = max_input_bytes
        self.max_tokens = max_tokens
        self.max_depth = max_depth
        self.max_expanded_nodes = max_expanded_nodes
        self.max_resolver_calls = max_resolver_calls

    def validate(self) raises:
        if (self.max_input_bytes <= 0 or self.max_tokens <= 0
            or self.max_depth <= 0 or self.max_expanded_nodes <= 0
            or self.max_resolver_calls <= 0):
            raise Error("GraphQL budget limits must be positive")


def _tokenize(query: String, limits: GraphQLLimits = GraphQLLimits()) raises -> PythonObject:
    """Tokenize a GraphQL document into a Python list of [kind, value]."""
    limits.validate()
    if query.byte_length() > limits.max_input_bytes:
        raise Error("GraphQL input byte budget exceeded")
    var tokens = Python.list()
    var closing_delimiters = List[Int]()
    var n = query.byte_length()
    var i = 0
    while i < n:
        var c = _char_at(query, i)
        if _is_ws(c):
            i += 1
            continue
        if len(tokens) >= limits.max_tokens:
            raise Error("GraphQL token budget exceeded")
        # Single-character punctuation tokens
        var simple = _punct(c)
        if simple != "":
            if simple == "{" or simple == "[" or simple == "(":
                if len(closing_delimiters) >= limits.max_depth:
                    raise Error("GraphQL parse depth budget exceeded")
                if c == 123:
                    closing_delimiters.append(125)
                elif c == 91:
                    closing_delimiters.append(93)
                else:
                    closing_delimiters.append(41)
            elif simple == "}" or simple == "]" or simple == ")":
                if len(closing_delimiters) == 0:
                    raise Error("GraphQL mismatched delimiter")
                if closing_delimiters[len(closing_delimiters) - 1] != c:
                    raise Error("GraphQL mismatched delimiter")
                _ = closing_delimiters.pop()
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
    if len(closing_delimiters) != 0:
        raise Error("GraphQL unclosed delimiter")
    return tokens


# ── Query document parser (recursive descent) ───────────────────────


def _token_kind(tokens: PythonObject, i: Int) raises -> String:
    if i < 0 or i >= len(tokens):
        return ""
    return String(tokens[i][0])


def _token_value(tokens: PythonObject, i: Int) raises -> PythonObject:
    if i < 0 or i >= len(tokens):
        return PythonObject(None)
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
            return PythonObject(True)
        if v == "false":
            return PythonObject(False)
        if v == "null":
            return PythonObject(None)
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
        # variable reference — keep a marker dict so the executor can
        # substitute the real value from the variables map later.
        _pos_set(pos, i + 1)
        var var_name = ""
        if _token_kind(tokens, _pos_get(pos)) == "IDENT":
            var_name = String(_token_value(tokens, _pos_get(pos)))
            _pos_set(pos, _pos_get(pos) + 1)
        var var_ref = Python.dict()
        _ = var_ref.__setitem__("__nova_var__", value=PythonObject(var_name))
        return var_ref
    # Unknown token — consume and return None
    _pos_set(pos, i + 1)
    return PythonObject(None)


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


def _parse_directives(tokens: PythonObject, pos: PythonObject) raises -> PythonObject:
    """Parse zero or more ``@dir(args)`` directives into a list of dicts."""
    var directives = Python.list()
    while _token_kind(tokens, _pos_get(pos)) == "@":
        _pos_set(pos, _pos_get(pos) + 1)
        var dir_name = ""
        if _token_kind(tokens, _pos_get(pos)) == "IDENT":
            dir_name = String(_token_value(tokens, _pos_get(pos)))
            _pos_set(pos, _pos_get(pos) + 1)
        var dir_args = Python.dict()
        if _token_kind(tokens, _pos_get(pos)) == "(":
            dir_args = _parse_arguments(tokens, pos)
        var d = Python.dict()
        _ = d.__setitem__("name", value=PythonObject(dir_name))
        _ = d.__setitem__("args", value=dir_args)
        _ = directives.append(d)
    return directives


def _parse_selection(tokens: PythonObject, pos: PythonObject) raises -> PythonObject:
    """Parse one selection: a field, a fragment spread, or an inline fragment.

    Field nodes carry ``field``/``args``/``selections``/``directives``.
    Fragment spreads carry ``spread`` (the fragment name); inline
    fragments carry ``inline_on`` (the type condition) and ``selections``.
    The executor expands fragments and applies the built-in
    ``@skip``/``@include`` directives.
    """
    var kind = _token_kind(tokens, _pos_get(pos))
    if kind == ".":
        # Fragment spread or inline fragment: `...Name` / `... on Type { }`
        while _token_kind(tokens, _pos_get(pos)) == ".":
            _pos_set(pos, _pos_get(pos) + 1)
        if _token_kind(tokens, _pos_get(pos)) != "IDENT":
            return PythonObject(None)
        var word = String(_token_value(tokens, _pos_get(pos)))
        _pos_set(pos, _pos_get(pos) + 1)
        var directives = _parse_directives(tokens, pos)
        if word == "on":
            # Inline fragment with a type condition.
            var type_name = ""
            if _token_kind(tokens, _pos_get(pos)) == "IDENT":
                type_name = String(_token_value(tokens, _pos_get(pos)))
                _pos_set(pos, _pos_get(pos) + 1)
            var trailing = _parse_directives(tokens, pos)
            if len(trailing) > 0:
                directives = directives.__add__(trailing)
            var sub = Python.list()
            if _token_kind(tokens, _pos_get(pos)) == "{":
                sub = _parse_selection_set(tokens, pos)
            var node = Python.dict()
            _ = node.__setitem__("inline_on", value=PythonObject(type_name))
            _ = node.__setitem__("selections", value=sub)
            _ = node.__setitem__("directives", value=directives)
            return node
        var spread = Python.dict()
        _ = spread.__setitem__("spread", value=PythonObject(word))
        _ = spread.__setitem__("directives", value=directives)
        return spread
    if kind == "@":
        # Stray directive where a selection was expected — consume and skip.
        _pos_set(pos, _pos_get(pos) + 1)
        if _token_kind(tokens, _pos_get(pos)) == "IDENT":
            _pos_set(pos, _pos_get(pos) + 1)
        if _token_kind(tokens, _pos_get(pos)) == "(":
            _ = _parse_arguments(tokens, pos)
        return PythonObject(None)
    if kind != "IDENT":
        _pos_set(pos, _pos_get(pos) + 1)
        return PythonObject(None)
    var name = String(_token_value(tokens, _pos_get(pos)))
    _pos_set(pos, _pos_get(pos) + 1)
    # GraphQL alias: `alias: field`.  The alias is the response key and
    # the IDENT that follows selects the schema field; without it a
    # document like `{ a: hello }` would look up a field named "a".
    var alias = ""
    if _token_kind(tokens, _pos_get(pos)) == ":":
        _pos_set(pos, _pos_get(pos) + 1)
        if _token_kind(tokens, _pos_get(pos)) == "IDENT":
            alias = name
            name = String(_token_value(tokens, _pos_get(pos)))
            _pos_set(pos, _pos_get(pos) + 1)
    var args = Python.dict()
    if _token_kind(tokens, _pos_get(pos)) == "(":
        args = _parse_arguments(tokens, pos)
    # Directives may appear before or after the sub-selection
    # (`field @dir { ... }` and `field { ... } @dir`).
    var directives = _parse_directives(tokens, pos)
    var sub = Python.list()
    if _token_kind(tokens, _pos_get(pos)) == "{":
        sub = _parse_selection_set(tokens, pos)
    var trailing = _parse_directives(tokens, pos)
    if len(trailing) > 0:
        directives = directives.__add__(trailing)
    var node = Python.dict()
    _ = node.__setitem__("field", value=PythonObject(name))
    _ = node.__setitem__("alias", value=PythonObject(alias))
    _ = node.__setitem__("args", value=args)
    _ = node.__setitem__("selections", value=sub)
    _ = node.__setitem__("directives", value=directives)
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


def _parse_fragment_definition(
    tokens: PythonObject, pos: PythonObject,
) raises -> PythonObject:
    """Parse ``fragment Name on TypeName { ... }``.

    Returns a dict ``{"name", "type", "selections"}``, or Python ``None``
    when the next tokens are not a fragment definition (the position is
    left untouched in that case).
    """
    var kind = _token_kind(tokens, _pos_get(pos))
    if kind != "IDENT":
        return PythonObject(None)
    if String(_token_value(tokens, _pos_get(pos))) != "fragment":
        return PythonObject(None)
    _pos_set(pos, _pos_get(pos) + 1)
    var name = ""
    if _token_kind(tokens, _pos_get(pos)) == "IDENT":
        name = String(_token_value(tokens, _pos_get(pos)))
        _pos_set(pos, _pos_get(pos) + 1)
    var on_word = ""
    if _token_kind(tokens, _pos_get(pos)) == "IDENT":
        on_word = String(_token_value(tokens, _pos_get(pos)))
        _pos_set(pos, _pos_get(pos) + 1)
    var type_name = ""
    if _token_kind(tokens, _pos_get(pos)) == "IDENT":
        type_name = String(_token_value(tokens, _pos_get(pos)))
        _pos_set(pos, _pos_get(pos) + 1)
    if on_word != "on":
        return PythonObject(None)
    var selections = Python.list()
    if _token_kind(tokens, _pos_get(pos)) == "{":
        selections = _parse_selection_set(tokens, pos)
    var frag = Python.dict()
    _ = frag.__setitem__("name", value=PythonObject(name))
    _ = frag.__setitem__("type", value=PythonObject(type_name))
    _ = frag.__setitem__("selections", value=selections)
    return frag


def _parse_operation(tokens: PythonObject, pos: PythonObject) raises -> PythonObject:
    var op_type = "query"
    var op_name = ""
    var kind = _token_kind(tokens, _pos_get(pos))
    if kind == "IDENT":
        var kw = String(_token_value(tokens, _pos_get(pos)))
        if kw == "query" or kw == "mutation" or kw == "subscription":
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
        return PythonObject(None)
    var selections = _parse_selection_set(tokens, pos)
    var op = Python.dict()
    _ = op.__setitem__("type", value=PythonObject(op_type))
    _ = op.__setitem__("name", value=PythonObject(op_name))
    _ = op.__setitem__("selections", value=selections)
    return op


def _parse_document(tokens: PythonObject) raises -> PythonObject:
    """Parse a full document into ``{"operations": [...], "fragments": [...]}``."""
    var ops = Python.list()
    var frags = Python.list()
    var pos = _mk_pos()
    while _token_kind(tokens, _pos_get(pos)) != "":
        var before = _pos_get(pos)
        var frag = _parse_fragment_definition(tokens, pos)
        if frag is not None:
            _ = frags.append(frag)
            continue
        var op = _parse_operation(tokens, pos)
        if op is not None:
            _ = ops.append(op)
        elif _pos_get(pos) == before:
            # No progress — advance to avoid an infinite loop
            _pos_set(pos, before + 1)
    var doc = Python.dict()
    _ = doc.__setitem__("operations", value=ops)
    _ = doc.__setitem__("fragments", value=frags)
    return doc
