"""OpenAPI 3.0 spec generation from Nova route descriptors.

Unlike flare's comptime spec generator, this module builds the spec
at runtime from ``RouteDesc`` values — each one carries method, path
template, summary, and an optional list of ``FieldConfig`` for the
request body JSON Schema.

The emitter produces deterministic JSON suitable for Swagger UI.

Added in v0.4: :func:`emit_openapi_from_router` auto-derives routes
from the Router trie (``walk_routes()``), eliminating manual
``RouteDesc`` construction for basic APIs.
"""

from std.collections import List
from nova.validation.field import FieldConfig
from nova.routing.router import Router, RouteMeta


# ── Route descriptor ─────────────────────────────────────────────


struct RouteDesc(Movable):
    """Describes one route for OpenAPI generation.

    Fields:
        method: HTTP method in lowercase (``get``, ``post``, ...).
        path: URI template with ``{param}`` placeholders.
        summary: Human-readable summary for the operation.
        has_request_body: ``True`` when the route accepts a JSON body.
        request_fields: List of ``FieldConfig`` for request body schema.
        tag: Grouping tag (``"users"``, ``"auth"``, etc.).
        requires_auth: ``True`` when the route is protected by Bearer JWT.
    """
    var method: String
    var path: String
    var summary: String
    var has_request_body: Bool
    var request_fields: List[FieldConfig]
    var tag: String
    var requires_auth: Bool

    def __init__(out self, method: String, path: String):
        self.method = method
        self.path = path
        self.summary = ""
        self.has_request_body = False
        self.request_fields = List[FieldConfig]()
        self.tag = ""
        self.requires_auth = True

    @staticmethod
    def new(
        method: String,
        path: String,
        summary: String = "",
        tag: String = "",
    ) -> Self:
        var d = Self(method=method.lower(), path=path)
        d.summary = summary
        d.tag = tag
        return d^

    def body_schema(mut self, var fields: List[FieldConfig]):
        """Attach request body field descriptions to this route."""
        self.has_request_body = True
        self.request_fields = fields^

    def public(mut self):
        """Mark the route as public (no authentication required)."""
        self.requires_auth = False


# ── JSON helpers ──────────────────────────────────────────────────


def _js(s: String) -> String:
    """Emit a JSON string literal (with escaping, byte-exact UTF-8)."""
    var out = String('"')
    var n = s.byte_length()
    var b = s.as_bytes()
    var run_start = 0
    for i in range(n):
        var c = b[i]
        if c == UInt8(ord('"')):
            out += s[byte=run_start:i]
            out += '\\"'
            run_start = i + 1
        elif c == UInt8(ord("\\")):
            out += s[byte=run_start:i]
            out += "\\\\"
            run_start = i + 1
        elif c == UInt8(ord("\n")):
            out += s[byte=run_start:i]
            out += "\\n"
            run_start = i + 1
        elif c == UInt8(ord("\r")):
            out += s[byte=run_start:i]
            out += "\\r"
            run_start = i + 1
        elif c == UInt8(ord("\t")):
            out += s[byte=run_start:i]
            out += "\\t"
            run_start = i + 1
    if run_start < n:
        out += s[byte=run_start:n]
    out += '"'
    return out^


def _field_to_json_schema(fc: FieldConfig) -> String:
    """Emit a single JSON Schema property from a ``FieldConfig``.

    Example output:
        ``"name":{"type":"string","minLength":1}``
    """
    var out = _js(fc.name) + ":{" + _js("type") + ":" + _js(fc.type_name)
    if fc.is_required():
        # in JSON Schema, required is handled at the parent level
        pass
    if fc.min_len() > 0:
        out += "," + _js("minLength") + ":" + String(fc.min_len())
    if fc.max_len() > 0:
        out += "," + _js("maxLength") + ":" + String(fc.max_len())
    var enum_vals = fc.enum_vals()
    if len(enum_vals) > 0:
        out += "," + _js("enum") + ":["
        for i in range(len(enum_vals)):
            if i > 0:
                out += ","
            out += _js(enum_vals[i])
        out += "]"
    if not fc.is_required():
        var def_val = fc.default_val()
        if def_val.byte_length() > 0:
            out += "," + _js("default") + ":" + _js(def_val)
    out += "}"
    return out^


# ── Main generator ───────────────────────────────────────────────


def emit_openapi_json(
    routes: List[RouteDesc],
    title: String,
    version: String,
    description: String = "",
) -> String:
    """Generate a complete OpenAPI 3.0 JSON document.

    Args:
        routes: List of route descriptors with optional body schemas.
        title: API title shown in Swagger UI.
        version: API version string.
        description: Optional API description.

    Returns:
        Deterministic OpenAPI 3.0 JSON as a ``String``.
    """
    # Extract path params from path templates like "/users/{id}/posts/{pid}".
    var out = String("{")
    out += _js("openapi") + ":" + _js("3.0.3")
    # -- info --
    out += "," + _js("info") + ":{"
    out += _js("title") + ":" + _js(title)
    out += "," + _js("version") + ":" + _js(version)
    if description.byte_length() > 0:
        out += "," + _js("description") + ":" + _js(description)
    out += "}"
    # -- servers --
    out += "," + _js("servers") + ":[{"
    out += _js("url") + ":" + _js("http://127.0.0.1:8080")
    out += "}]"
    # -- tags --
    out += "," + _js("tags") + ":" + _emit_tags(routes)
    # -- paths --
    out += "," + _js("paths") + ":" + _emit_paths(routes)
    # -- global security --
    out += "," + _js("security") + ":[{" + _js("bearerAuth") + ":[]}]"
    # -- components (security schemes) --
    out += "," + _js("components") + ":{"
    out += _js("securitySchemes") + ":{"
    out += _js("bearerAuth") + ":{"
    out += _js("type") + ":" + _js("http")
    out += "," + _js("scheme") + ":" + _js("bearer")
    out += "," + _js("bearerFormat") + ":" + _js("JWT")
    out += "}}"
    out += "}"
    out += "}"
    return out^


# ── Internal emitters ────────────────────────────────────────────


def _emit_tags(routes: List[RouteDesc]) -> String:
    """Emit the ``tags`` array from unique tags in route descriptors."""
    var seen = List[String]()
    var out = "["
    var first = True
    for i in range(len(routes)):
        var tag = routes[i].tag
        if tag.byte_length() == 0:
            continue
        var is_dup = False
        for j in range(len(seen)):
            if seen[j] == tag:
                is_dup = True
                break
        if is_dup:
            continue
        seen.append(tag)
        if not first:
            out += ","
        first = False
        out += "{" + _js("name") + ":" + _js(tag) + "}"
    out += "]"
    return out^


def _emit_paths(routes: List[RouteDesc]) -> String:
    """Emit the ``paths`` object, merging operations under the same template."""
    # Group routes by path template.
    var templates = List[String]()  # ordered, unique
    var path_routes = List[List[Int]]()  # list of route indices per template
    for i in range(len(routes)):
        var tpl = routes[i].path
        var found = -1
        for j in range(len(templates)):
            if templates[j] == tpl:
                found = j
                break
        if found >= 0:
            path_routes[found].append(i)
        else:
            templates.append(tpl)
            var indices = List[Int]()
            indices.append(i)
            path_routes.append(indices^)

    var out = "{"
    for p in range(len(templates)):
        if p > 0:
            out += ","
        out += _js(templates[p]) + ":{"
        var indices = path_routes[p].copy()
        for r in range(len(indices)):
            if r > 0:
                out += ","
            out += _emit_operation(routes[indices[r]])
        out += "}"
    out += "}"
    return out^


def _emit_operation(desc: RouteDesc) -> String:
    """Emit a single OpenAPI operation object."""
    # Extract path params from the template.
    var path_params = _extract_path_params(desc.path)

    var out = _js(desc.method) + ":{"
    out += _js("operationId") + ":" + _js(_make_op_id(desc.method, desc.path))
    if desc.tag.byte_length() > 0:
        out += "," + _js("tags") + ":[" + _js(desc.tag) + "]"
    if desc.summary.byte_length() > 0:
        out += "," + _js("summary") + ":" + _js(desc.summary)

    # -- security override --
    if not desc.requires_auth:
        out += "," + _js("security") + ":[]"

    # -- parameters (path params) --
    if len(path_params) > 0:
        out += "," + _js("parameters") + ":["
        for i in range(len(path_params)):
            if i > 0:
                out += ","
            out += "{"
            out += _js("name") + ":" + _js(path_params[i])
            out += "," + _js("in") + ":" + _js("path")
            out += "," + _js("required") + ":true"
            out += "," + _js("schema") + ":{" + _js("type") + ":" + _js("string") + "}"
            out += "}"
        out += "]"

    # -- requestBody (if has schema) --
    if desc.has_request_body:
        out += "," + _js("requestBody") + ":{"
        out += _js("required") + ":true"
        out += "," + _js("content") + ":{"
        out += _js("application/json") + ":{"
        out += _js("schema") + ":" + _emit_request_schema(desc.request_fields)
        out += "}}}"

    # -- responses --
    out += "," + _js("responses") + ":{"
    out += _js("200") + ":{" + _js("description") + ":" + _js("Successful Response")
    out += ","
    # Add content to 200 response if it's a GET.
    if desc.method == "get":
        out += _js("content") + ":{"
        out += _js("application/json") + ":{" + _js("schema") + ":{" + _js("type") + ":" + _js("object") + "}}"
        out += "}"
    else:
        out += _js("content") + ":{"
        out += _js("application/json") + ":{" + _js("schema") + ":{" + _js("type") + ":" + _js("object") + "}}"
        out += "}"
    out += "}"
    out += "," + _js("422") + ":{" + _js("description") + ":" + _js("Validation Error")
    out += "," + _js("content") + ":{"
    out += _js("application/json") + ":{"
    out += _js("schema") + ":" + _emit_validation_error_schema()
    out += "}}}"

    out += "}"
    out += "}"
    return out^


def _emit_request_schema(fields: List[FieldConfig]) -> String:
    """Emit the JSON Schema for a request body from field configs."""
    var out = "{"
    out += _js("type") + ":" + _js("object")
    # -- properties --
    out += "," + _js("properties") + ":{"
    for i in range(len(fields)):
        if i > 0:
            out += ","
        out += _field_to_json_schema(fields[i])
    out += "}"
    # -- required array --
    var req_count = 0
    for i in range(len(fields)):
        if fields[i].is_required():
            req_count += 1
    if req_count > 0:
        out += "," + _js("required") + ":["
        var written = 0
        for i in range(len(fields)):
            if fields[i].is_required():
                if written > 0:
                    out += ","
                out += _js(fields[i].name)
                written += 1
        out += "]"
    out += "}"
    return out^


def _emit_validation_error_schema() -> String:
    """Emit the JSON Schema for a 422 validation error response."""
    var out = "{"
    out += _js("type") + ":" + _js("object")
    out += "," + _js("properties") + ":{"
    out += _js("detail") + ":{"
    out += _js("type") + ":" + _js("array")
    out += "," + _js("items") + ":{"
    out += _js("type") + ":" + _js("object")
    out += "," + _js("properties") + ":{"
    out += _js("loc") + ":{" + _js("type") + ":" + _js("array") + "," + _js("items") + ":{" + _js("type") + ":" + _js("string") + "}}"
    out += "," + _js("msg") + ":{" + _js("type") + ":" + _js("string") + "}"
    out += "," + _js("type") + ":{" + _js("type") + ":" + _js("string") + "}"
    # Close: inner-properties, items+detail, outer-properties+schema-root
    out += "}"
    out += "}}"
    out += "}}"
    return out^


# ── Helpers ──────────────────────────────────────────────────────


def _extract_path_params(path: String) -> List[String]:
    """Extract ``{name}`` placeholders from a path template."""
    var out = List[String]()
    var i = 0
    var n = path.byte_length()
    var p = path.unsafe_ptr()
    while i < n:
        if Int(p[unsafe_offset=i]) == ord("{"):
            var start = i + 1
            i += 1
            while i < n and Int(p[unsafe_offset=i]) != ord("}"):
                i += 1
            if i > start:
                out.append(String(path[byte=start:i]))
        i += 1
    return out^


def _make_op_id(method: String, path: String) -> String:
    """Build a stable operationId: method + sanitised path.

    Replaces non-alphanumeric characters with ``_``.
    """
    var out = method
    var p = path.unsafe_ptr()
    for i in range(path.byte_length()):
        var c = Int(p[unsafe_offset=i])
        var alnum = (
            (c >= 48 and c <= 57)
            or (c >= 65 and c <= 90)
            or (c >= 97 and c <= 122)
        )
        if alnum:
            out += chr(c)
        elif c == ord("{") or c == ord("}"):
            pass  # skip curly braces
        else:
            out += "_"
    return out^


# ── Auto-derivation from Router ────────────────────────────────────


def auto_route_descs(router: Router) raises -> List[RouteDesc]:
    """Derive ``RouteDesc`` values from a ``Router``'s registered routes.

    Uses :meth:`Router.walk_routes` to discover all HTTP methods,
    path templates, and path parameters. The generated descriptors
    have empty summaries and no request body schemas — they serve
    as a skeleton that can be enriched manually.

    Args:
        router: A Nova ``Router`` with routes already registered.

    Returns:
        ``List[RouteDesc]`` with one entry per (method, path) pair.
    """
    var metas = router.walk_routes()
    var descs = List[RouteDesc]()
    for i in range(len(metas)):
        var meta = metas[i].copy()
        var desc = RouteDesc(method=meta.method.lower(), path=meta.path)
        var tag = _path_tag(meta.path)
        if tag.byte_length() > 0:
            desc.tag = tag
        descs.append(desc^)
    return descs^


def emit_openapi_from_router(
    router: Router,
    title: String,
    version: String,
    description: String = "",
) raises -> String:
    """Generate a complete OpenAPI 3.0 JSON document from a ``Router``.

    Auto-discovers routes via ``walk_routes()``, building lightweight
    descriptors without body schemas. Provides the fastest path to a
    working Swagger UI for a basic CRUD API.

    Args:
        router: Nova ``Router`` with registered routes.
        title: API title for Swagger UI.
        version: API version string.
        description: Optional API description.

    Returns:
        Deterministic OpenAPI 3.0 JSON as ``String``.
    """
    var descs = auto_route_descs(router)
    return emit_openapi_json(descs^, title, version, description)


def _path_tag(path: String) -> String:
    """Extract a tag from the first non-empty path segment.

    ``/users/{id}/posts`` → ``"Users"``; ``/`` → ``""``.
    """
    var n = path.byte_length()
    var p = path.unsafe_ptr()
    var start = 0
    if n > 0 and Int(p.unsafe_offset(0)[]) == ord("/"):
        start = 1
    var end = start
    while end < n and Int(p.unsafe_offset(end)[]) != ord("/"):
        end += 1
    if end <= start:
        return ""
    var raw = String(path[byte=start:end])
    if raw.byte_length() == 0:
        return ""
    # Title-case: uppercase first letter, lowercase rest
    var tag = String(capacity=raw.byte_length())
    var rp = raw.unsafe_ptr()
    var first = Int(rp.unsafe_offset(0)[])
    if first >= 97 and first <= 122:
        tag += chr(first - 32)
    else:
        tag += chr(first)
    for i in range(1, raw.byte_length()):
        var c = Int(rp.unsafe_offset(i)[])
        if c >= 65 and c <= 90:
            tag += chr(c + 32)
        else:
            tag += chr(c)
    return tag^
