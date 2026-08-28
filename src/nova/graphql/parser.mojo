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
