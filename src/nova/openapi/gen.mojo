"""OpenAPI 3.0 spec generation from Nova route descriptors.

Unlike flare's comptime spec generator, this module builds the spec
at runtime from ``RouteDesc`` values — each one carries method, path
template, summary, and an optional list of ``FieldConfig`` for the
request body JSON Schema.

Nested structs inside auto-derived schemas (``List[blog.Item]``,
``Optional[blog.Address]``) are referenced with ``$ref`` →
``#/components/schemas/<short-name>`` rather than inlined — Mojo's
compile-time reflection cannot destructure a nested struct out of its
enclosing type, so the shape resolves through a registered component
(ring-safe).  Register components on the emit call (see
:func:`schema_component` / ``component_schemas``); references that do
not resolve are rejected loudly instead of silently becoming ``{}``.

The emitter produces deterministic JSON suitable for Swagger UI.

Added in v0.4: :func:`emit_openapi_from_router` auto-derives routes
from the Router trie (``walk_routes()``), eliminating manual
``RouteDesc`` construction for basic APIs.
"""

from std.collections import List, Optional
from nova.validation.field import FieldConfig
from nova.routing.router import Router, RouteMeta


# ── Security scheme ──────────────────────────────────────────────


struct SecurityScheme(Movable, Copyable):
    """Description of one OpenAPI security scheme.

    Emitted under ``components/securitySchemes``.  Supported kinds:

    - ``kind="http"`` — HTTP auth, ``http_scheme="bearer"`` (default,
      with an optional ``bearer_format``) or ``"basic"``.
    - ``kind="apiKey"`` — API key carried in a ``header``, ``query``
      parameter or ``cookie`` (``api_key_in`` / ``api_key_name``).

    ``oauth2`` / ``openIdConnect`` are deliberately not emitted by this
    generator (no first-class support in Nova's auth surface).

    Fields:
        name: Scheme key in the ``components/securitySchemes`` map.
        kind: ``"http"`` (default) or ``"apiKey"``.
        http_scheme: for ``kind="http"`` — ``"bearer"`` or ``"basic"``.
        bearer_format: optional (e.g. ``"JWT"``); only for bearer.
        api_key_in: for ``kind="apiKey"`` — header/query/cookie.
        api_key_name: for ``kind="apiKey"`` — header/query/cookie name.
        description: optional human-readable description.
    """
    var name: String
    var kind: String
    var http_scheme: String
    var bearer_format: String
    var api_key_in: String
    var api_key_name: String
    var description: String

    def __init__(out self, name: String, kind: String = "http"):
        self.name = name
        self.kind = kind
        self.http_scheme = "bearer"
        self.bearer_format = "JWT"
        self.api_key_in = "header"
        self.api_key_name = ""
        self.description = ""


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
        route_schemes: Per-route security-scheme override — unset means
            "inherit the document-level security" (default bearerAuth),
            an empty list means public, a non-empty list pins exactly
            those scheme names (OR semantics per OpenAPI).
        response_schema: Explicit JSON-Schema fragment for the 200 body
            (from :func:`struct_json_schema` or hand-written); empty
            keeps the default ``{"type":"object"}`` placeholder.
        request_schema_override: Explicit request-body JSON-Schema
            fragment that replaces the ``FieldConfig``-derived schema.
    """
    var method: String
    var path: String
    var summary: String
    var has_request_body: Bool
    var request_fields: List[FieldConfig]
    var tag: String
    var requires_auth: Bool
    var route_schemes: Optional[List[String]]
    var response_schema: String
    var request_schema_override: String

    def __init__(out self, method: String, path: String):
        self.method = method
        self.path = path
        self.summary = ""
        self.has_request_body = False
        self.request_fields = List[FieldConfig]()
        self.tag = ""
        self.requires_auth = True
        self.route_schemes = Optional[List[String]]()
        self.response_schema = ""
        self.request_schema_override = ""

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

    def auth(mut self, var schemes: List[String]):
        """Pin this route to exactly the given security-scheme names.

        The emitted operation carries ``security: [{name: []}, ...]``
        (one entry per name — OR semantics).  An empty list marks the
        route public.  Unset routes inherit the document-level
        ``security`` (default ``bearerAuth``).
        """
        self.route_schemes = Optional(schemes^)

    def set_response_schema(mut self, schema_json: String):
        """Bind an explicit JSON-Schema fragment for the 200 body.

        Pass the output of :func:`struct_json_schema` or any
        ``{"type": ...}`` object fragment.
        """
        self.response_schema = schema_json

    def set_request_schema(mut self, schema_json: String):
        """Replace the ``FieldConfig``-derived request body schema with
        an explicit JSON-Schema fragment."""
        self.request_schema_override = schema_json
        self.has_request_body = True


# ── Schema components & reference validation ──────────────────────


struct SchemaComponent(Movable, Copyable):
    """A named JSON-Schema component emitted under ``components/schemas``.

    Auto-derived schemas reference nested structs by ``$ref`` instead
    of inlining them (see :func:`struct_json_schema`); each referenced
    name must be registered as a component on the emit call or the
    emitter raises.  :func:`schema_component` builds an entry from a
    struct in one call.

    Fields:
        name: Key in ``components/schemas``.  :func:`schema_component`
            derives it automatically as the short (last dot-separated
            segment) struct name — the same key ``struct_json_schema``
            uses in its ``$ref`` targets.
        schema: JSON-Schema object fragment for the component (e.g. the
            output of :func:`struct_json_schema`).
    """

    var name: String
    var schema: String

    def __init__(out self, name: String, schema: String):
        self.name = name
        self.schema = schema


def schema_component[T: Movable]() raises -> SchemaComponent:
    """Build a ``components/schemas`` entry from struct *T* in one call.

    The component name is the short struct name (``blog.Item`` →
    ``"Item"``) — the exact key :func:`struct_json_schema` emits in
    ``$ref`` targets for nested structs, so registering the component
    satisfies the reference.  Example::

        var comps = List[SchemaComponent]()
        comps.append(schema_component[Item]())
        var spec = emit_openapi_json(routes^, "API", "1.0.0",
                                     component_schemas=Optional(comps^))
    """
    return SchemaComponent(
        _short_name(String(reflect[T].name())), struct_json_schema[T]()
    )


def _short_name(qualified: String) -> String:
    """Last dot-separated segment of a reflected type name.

    ``"blog.Item"`` → ``"Item"``; input returned unchanged when the
    name carries no dot.
    """
    var r = _char_rindex(qualified, ord("."))
    if r < 0:
        return String(qualified)
    return String(qualified[byte=r + 1: qualified.byte_length()])


def _char_rindex(hay: String, ch: Int) -> Int:
    """Byte index of the last occurrence of byte ``ch``; ``-1`` if absent."""
    var p = hay.unsafe_ptr()
    var i = hay.byte_length() - 1
    while i >= 0:
        if Int(p.unsafe_offset(i)[]) == ch:
            return i
        i -= 1
    return -1


def _ref_targets(text: String) raises -> List[String]:
    """Collect every ``"$ref":"#/components/schemas/<name>"`` name.

    Scans the raw fragment byte-wise for the exact reference prefix and
    returns each referenced short name in document order.
    """
    var out = List[String]()
    var prefix = '"$ref":"#/components/schemas/'
    var pn = prefix.byte_length()
    var pp = prefix.unsafe_ptr()
    var tp = text.unsafe_ptr()
    var n = text.byte_length()
    var i = 0
    while i + pn <= n:
        var matched = True
        for j in range(pn):
            if Int(tp.unsafe_offset(i + j)[]) != Int(pp.unsafe_offset(j)[]):
                matched = False
                break
        if matched:
            var end = i + pn
            var start_name = end
            while end < n and Int(tp.unsafe_offset(end)[]) != ord('"'):
                end += 1
            if end > start_name:
                out.append(String(text[byte=start_name:end]))
            i = end
        else:
            i += 1
    return out^


def _append_unique_refs(text: String, mut dst: List[String]) raises:
    """Append each distinct ``$ref`` target from *text* to *dst*."""
    var refs = _ref_targets(text)
    for i in range(len(refs)):
        var r = refs[i]
        var dup = False
        for j in range(len(dst)):
            if dst[j] == r:
                dup = True
                break
        if not dup:
            dst.append(r^)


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
    server_url: String = "",
    extra_schemes: Optional[List[SecurityScheme]] = None,
    component_schemas: Optional[List[SchemaComponent]] = None,
) raises -> String:
    """Generate a complete OpenAPI 3.0 JSON document.

    Args:
        routes: List of route descriptors with optional body schemas.
        title: API title shown in Swagger UI.
        version: API version string.
        description: Optional API description.
        server_url: Base URL for the single ``servers`` entry.  Empty
            keeps the historical default ``http://127.0.0.1:8080``.
        extra_schemes: Additional security schemes to declare under
            ``components/securitySchemes`` (the built-in ``bearerAuth``
            is always present).  Per-route usage is expressed with
            :meth:`RouteDesc.auth`.
        component_schemas: Named schemas to emit under
            ``components/schemas``.  Auto-derived schemas reference
            nested structs by ``$ref`` (see :func:`struct_json_schema`);
            every referenced name must be registered here or the emitter
            raises instead of emitting a broken document.
            :func:`schema_component` builds one entry from a struct.

    Returns:
        Deterministic OpenAPI 3.0 JSON as a ``String``.
    """
    # Validate schema-component references before assembling output so a
    # dangling ``$ref`` fails loudly (never a silent ``{}`` item).
    var comp_names = List[String]()
    var comp_texts = List[String]()
    if component_schemas:
        var n_comps = len(component_schemas.value())
        for ci in range(n_comps):
            var cname = component_schemas.value()[ci].name
            if cname.byte_length() == 0:
                raise Error("schema component name must not be empty")
            for j in range(len(comp_names)):
                if comp_names[j] == cname:
                    raise Error(
                        "duplicate schema component name '" + cname + "'"
                    )
            comp_names.append(cname^)
            var cschema = component_schemas.value()[ci].schema
            comp_texts.append(cschema^)
    var seen_refs = List[String]()
    for i in range(len(routes)):
        if routes[i].response_schema.byte_length() > 0:
            _append_unique_refs(routes[i].response_schema, seen_refs)
        if routes[i].request_schema_override.byte_length() > 0:
            _append_unique_refs(routes[i].request_schema_override, seen_refs)
    for i in range(len(comp_texts)):
        _append_unique_refs(comp_texts[i], seen_refs)
    for i in range(len(seen_refs)):
        var ref_name = seen_refs[i]
        var found = False
        for j in range(len(comp_names)):
            if comp_names[j] == ref_name:
                found = True
                break
        if not found:
            raise Error(
                "OpenAPI schema references '#/components/schemas/"
                + ref_name
                + "' but no component with that name is registered; "
                + "pass component_schemas=[schema_component[T]()] "
                + "to emit_openapi_json / emit_openapi_from_router"
            )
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
    var srv_url = server_url
    if srv_url.byte_length() == 0:
        srv_url = "http://127.0.0.1:8080"
    out += "," + _js("servers") + ":[{"
    out += _js("url") + ":" + _js(srv_url)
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
    out += "}"  # close bearerAuth
    if extra_schemes:
        var extras_count = len(extra_schemes.value())
        for si in range(extras_count):
            out += "," + _emit_scheme_def(extra_schemes.value()[si].copy())
    out += "}"  # close securitySchemes
    if component_schemas:
        if len(component_schemas.value()) > 0:
            out += "," + _js("schemas") + ":{"
            var n_comps = len(component_schemas.value())
            for si in range(n_comps):
                if si > 0:
                    out += ","
                out += _js(component_schemas.value()[si].name)
                out += ":" + component_schemas.value()[si].schema
            out += "}"  # close schemas
    out += "}"  # close components
    out += "}"  # close root document
    return out^


def _emit_scheme_def(sch: SecurityScheme) raises -> String:
    """Emit one ``components/securitySchemes`` entry from a scheme desc."""
    var out = _js(sch.name) + ":{"
    if sch.kind == "apiKey":
        out += _js("type") + ":" + _js("apiKey")
        out += "," + _js("in") + ":" + _js(sch.api_key_in)
        out += "," + _js("name") + ":" + _js(sch.api_key_name)
    elif sch.kind == "http":
        out += _js("type") + ":" + _js("http")
        out += "," + _js("scheme") + ":" + _js(sch.http_scheme)
        if sch.http_scheme == "bearer":
            out += "," + _js("bearerFormat") + ":" + _js(sch.bearer_format)
    else:
        raise Error(
            "SecurityScheme kind '" + sch.kind
            + "' not supported (use 'http' or 'apiKey')"
        )
    if sch.description.byte_length() > 0:
        out += "," + _js("description") + ":" + _js(sch.description)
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
    if desc.route_schemes:
        var scheme_count = len(desc.route_schemes.value())
        if scheme_count == 0:
            out += "," + _js("security") + ":[]"
        else:
            out += "," + _js("security") + ":["
            for si in range(scheme_count):
                if si > 0:
                    out += ","
                out += "{" + _js(desc.route_schemes.value()[si]) + ":[]}"
            out += "]"
    elif not desc.requires_auth:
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
        out += _js("schema") + ":"
        if desc.request_schema_override.byte_length() > 0:
            out += desc.request_schema_override
        else:
            out += _emit_request_schema(desc.request_fields)
        out += "}}}"

    # -- responses --
    out += "," + _js("responses") + ":{"
    out += _js("200") + ":{" + _js("description") + ":" + _js("Successful Response")
    out += "," + _js("content") + ":{"
    out += _js("application/json") + ":{"
    out += _js("schema") + ":"
    if desc.response_schema.byte_length() > 0:
        out += desc.response_schema
    else:
        out += "{" + _js("type") + ":" + _js("object") + "}"
    out += "}}"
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


def path_tag(path: String) -> String:
    """Extract an OpenAPI grouping tag from the first path segment.

    ``/users/{id}/posts`` → ``"Users"``; ``/`` → ``""``.  Public helper
    for callers that build ``RouteDesc`` values directly (the Nova
    facade uses it when auto-mounting ``/docs``).
    """
    return _path_tag(path)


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
        # Validation/doc 同源: a route that declared a body Schema at
        # registration documents the same field constraints here, so the
        # generated requestBody matches what the dispatcher actually
        # enforces (a 422 gate).  Routes without one stay schema-less.
        if meta.schema:
            desc.body_schema(meta.schema.value().fields.copy())
        descs.append(desc^)
    return descs^


def emit_openapi_from_router(
    router: Router,
    title: String,
    version: String,
    description: String = "",
    server_url: String = "",
    extra_schemes: Optional[List[SecurityScheme]] = None,
    component_schemas: Optional[List[SchemaComponent]] = None,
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
        server_url: Base URL for the single ``servers`` entry; empty
            keeps the default ``http://127.0.0.1:8080``.
        extra_schemes: Additional ``components/securitySchemes``
            declarations besides the built-in ``bearerAuth``.
        component_schemas: Named schemas for ``components/schemas``
            (see :func:`emit_openapi_json`).

    Returns:
        Deterministic OpenAPI 3.0 JSON as ``String``.
    """
    var descs = auto_route_descs(router)
    return emit_openapi_json(
        descs, title, version, description, server_url, extra_schemes,
        component_schemas,
    )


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
    var tag = String(capacity_bytes=raw.byte_length())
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


# ── Struct reflection (auto JSON Schema) ─────────────────────────


def struct_json_schema[T: Movable]() raises -> String:
    """Auto-derive an object JSON Schema from a Mojo struct's fields.

    Reflects *T* at compile time: every ``var`` field becomes a
    ``properties`` entry, mapped from its Mojo type — ``Bool`` →
    boolean, ``Int``/``Int64``/… → integer, ``Float32``/``Float64`` →
    number, ``String`` → string, ``List[X]`` → array (the item type is
    mapped by the same rules), and ``Optional[X]`` → *X* (field left
    out of ``required``).

    Custom nested structs (module-qualified names such as
    ``blog.Item``) map to a ``$ref`` of ``#/components/schemas/<short
    name>`` instead of an empty object — JSON Schema resolves the
    shape through a registered component, which keeps the reference
    ring-safe.  Register the components on the emit call (see
    :func:`schema_component` and the ``component_schemas`` parameter of
    :func:`emit_openapi_json`); a dangling reference is rejected at
    emit time rather than silently degrading.  Unknown scalar types
    fall back to ``string``.  Override any entry by attaching a
    hand-written fragment with :meth:`RouteDesc.set_request_schema` /
    :meth:`RouteDesc.set_response_schema` instead.

    Parameters:
        T: A plain Mojo struct with ``var`` fields (must be ``Movable``).

    Returns:
        A JSON-Schema object fragment as ``String``, ready to feed to
        :meth:`RouteDesc.set_response_schema` / :meth:`RouteDesc.set_request_schema`.
    """
    comptime field_names = reflect[T].field_names()
    comptime field_types = reflect[T].field_types()
    comptime field_count = reflect[T].field_count()
    var out = String("{")
    out += _js("type") + ":" + _js("object")
    out += "," + _js("properties") + ":{"
    var has_prop = False
    comptime for i in range(field_count):
        comptime cname = field_names[i]
        if has_prop:
            out += ","
        has_prop = True
        var res = _prop_for_field[field_types[i]](String(cname))
        out += res[0]
    out += "}"
    # Second pass collects required names (keeps declaration order).
    var req = List[String]()
    comptime for i in range(field_count):
        comptime cname = field_names[i]
        var res = _prop_for_field[field_types[i]](String(cname))
        if res[1]:
            req.append(res[2])
    if len(req) > 0:
        out += "," + _js("required") + ":["
        for i in range(len(req)):
            if i > 0:
                out += ","
            out += _js(req[i])
        out += "]"
    out += "}"
    return out^


def _prop_for_field[F: AnyType](nm: String) raises -> Tuple[String, Bool, String]:
    """Reflect one field: returns (JSON property fragment, required, name)."""
    var tname = String(reflect[F].name())
    var req = True
    var optional_prefix = "std.collections.optional.Optional["
    if tname.find(optional_prefix) == 0:
        req = False
        var inner = String(tname[byte=optional_prefix.byte_length(): tname.byte_length() - 1])
        return Tuple[String, Bool, String](_js(nm) + ":" + _json_type_of(inner), req, nm)
    return Tuple[String, Bool, String](_js(nm) + ":" + _json_type_of(tname), req, nm)


def _json_type_of(t: String) -> String:
    """Map a reflected type name to a JSON Schema fragment.

    Scalar heuristics cover ``Bool``/``String``/ints/``SIMD``/floats;
    ``List[X]`` maps to an array whose items follow the same rules.
    Module-qualified names (custom structs such as ``tutorial.User``)
    map to a ``$ref`` of ``#/components/schemas/<short-name>`` — emit
    with a registered component (see :func:`schema_component`); a
    dangling reference is rejected at emit time instead of silently
    degrading to ``{}``.
    """
    if t == "Bool":
        return "{" + _js("type") + ":" + _js("boolean") + "}"
    if t == "String":
        return "{" + _js("type") + ":" + _js("string") + "}"
    var li = _sub_index(t, "List[")
    if li >= 0:
        var close = _char_index(t, ord("]"), li + 5)
        if close > li + 5:
            var inner = String(t[byte=li + 5: close])
            return (
                "{" + _js("type") + ":" + _js("array")
                + "," + _js("items") + ":" + _json_type_of(inner) + "}"
            )
        return "{" + _js("type") + ":" + _js("array") + "}"
    if _sub_index(t, "SIMD[DType.float") >= 0:
        return "{" + _js("type") + ":" + _js("number") + "}"
    if _sub_index(t, "SIMD[DType.") >= 0:
        return "{" + _js("type") + ":" + _js("integer") + "}"
    # Module-qualified names (e.g. "blog.Item") are custom structs:
    # JSON Schema resolves their shape via $ref to a registered
    # component (ring-safe; dangling refs rejected at emit time).
    if _sub_index(t, ".") >= 0:
        return (
            "{" + _js("$ref") + ":" + _js("#/components/schemas/"
            + _short_name(t)) + "}"
        )
    return "{" + _js("type") + ":" + _js("string") + "}"


def _sub_index(hay: String, needle: String) -> Int:
    """Byte-wise substring index (strstr); ``-1`` when absent."""
    var hp = hay.unsafe_ptr()
    var np = needle.unsafe_ptr()
    var hn = hay.byte_length()
    var nn = needle.byte_length()
    if nn == 0:
        return 0
    if hn < nn:
        return -1
    for i in range(0, hn - nn + 1):
        var ok = True
        for j in range(nn):
            if Int(hp.unsafe_offset(i + j)[]) != Int(np.unsafe_offset(j)[]):
                ok = False
                break
        if ok:
            return i
    return -1


def _char_index(hay: String, ch: Int, start_at: Int) -> Int:
    """Byte index of the first occurrence of byte ``ch`` at/after start."""
    var start = start_at
    var p = hay.unsafe_ptr()
    var n = hay.byte_length()
    if start < 0:
        start = 0
    for i in range(start, n):
        if Int(p.unsafe_offset(i)[]) == ch:
            return i
    return -1
