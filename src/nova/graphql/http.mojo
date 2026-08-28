# ── Nova GraphQL — HTTP mount ───────────────────────────────────────
# GraphQL-over-HTTP support (POST /graphql, JSON body with
# ``query`` / ``operationName`` / ``variables``).
#
# Mounting follows the same pattern as ``nova.devtools``: the schema's
# Python-backed collections are snapshotted into ``sys._nova_graphql``,
# and the route handler is a module-level (thin) closure that reads the
# snapshot on every request.  This keeps the handler free of captures
# while remaining live (Python objects are shared by reference).

from std.python import Python, PythonObject
from flare.http import Response
from nova.app import Nova
from nova.core.request import NovaRequest
from nova.graphql.types import GraphQLSchema
from nova.http.responses import json as _json_response


# ── Mounted state ──────────────────────────────────────────────────


def _gql_state() raises -> PythonObject:
    """Return the mounted GraphQL state dict from ``sys._nova_graphql``."""
    var sys_mod = Python.import_module("sys")
    var _has = Python.evaluate("lambda m: hasattr(m, '_nova_graphql')")(sys_mod)
    if Int(py=Python.int(_has)) == 0:
        raise Error(
            "GraphQL state not mounted: call GraphQLHandler.register_routes(app) first"
        )
    return sys_mod._nova_graphql


def _gql_json(obj: PythonObject) raises -> String:
    """Serialize a Python object to a JSON string."""
    var s = Python.evaluate(
        "lambda o: __import__('json').dumps(o, ensure_ascii=False, default=str)"
    )(obj)
    return String(s)


def _gql_error(message: String) raises -> PythonObject:
    """Build the standard GraphQL error payload ``{"errors": [...]}``."""
    var err = Python.dict()
    _ = err.__setitem__("message", value=PythonObject(message))
    var errors = Python.list()
    _ = errors.append(err)
    var payload = Python.dict()
    _ = payload.__setitem__("errors", value=errors)
    return payload


# ── Route handler (module-level, thin) ─────────────────────────────


def _gql_handler(req: NovaRequest) raises -> Response:
    """Handle ``POST /graphql`` per the GraphQL-over-HTTP request format.

    Body: ``{"query": "...", "operationName": "?", "variables": {...}?}``.
    Responds 200 with ``{"data": ..., "errors": [...]}`` on success, or
    400 with an error payload for an empty/malformed request.
    """
    var st = _gql_state()
    var body = req.body_text()
    if body.byte_length() == 0:
        return _json_response(_gql_json(_gql_error("Empty request body")), status=400)

    var payload: PythonObject = Python.dict()
    try:
        payload = Python.evaluate(
            "lambda b: __import__('json').loads(b)"
        )(PythonObject(body))
    except:
        return _json_response(
            _gql_json(_gql_error("Invalid JSON body")), status=400
        )

    var get = Python.evaluate("lambda d, k, dv=None: d.get(k, dv)")
    var query = get(payload, PythonObject("query"))
    if query is None:
        return _json_response(
            _gql_json(_gql_error("Missing 'query' field")), status=400
        )

    var op_name = get(payload, PythonObject("operationName"), PythonObject(""))
    var variables = get(payload, PythonObject("variables"))

    var schema = GraphQLSchema.from_state(st)
    var context = Python.dict()
    if variables is not None:
        _ = context.__setitem__("variables", value=variables)
    var result = schema.execute_operation(
        String(query), String(op_name), context
    )
    return _json_response(_gql_json(result), status=200)


# ── Public handler ─────────────────────────────────────────────────


struct GraphQLHandler:
    """Mount a ``GraphQLSchema`` over HTTP (default ``POST /graphql``).

    Example:
        var schema = GraphQLSchema()
        schema.query("hello", "String", resolver_fn)
        var gql = GraphQLHandler(schema^)
        gql.register_routes(app)
    """

    var _state: PythonObject

    def __init__(out self, var schema: GraphQLSchema) raises:
        self._state = schema.export_state()

    def register_routes(mut self, mut app: Nova, path: String = "/graphql") raises:
        """Attach the GraphQL endpoint to *app*.

        Only the POST route is registered (standard GraphQL-over-HTTP
        requests are POSTs carrying a JSON body).
        """
        var sys_mod = Python.import_module("sys")
        sys_mod._nova_graphql = self._state
        app.post(path, _gql_handler)
