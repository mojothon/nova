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
from json.prelude import Value, dumps, loads
from nova.http import Response
from nova.app import Nova
from nova.core.request import NovaRequest
from nova.graphql.types import GraphQLSchema, _py_to_value
from nova.http.streaming import background_stream_response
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


def _gql_error(message: String) raises -> Value:
    """Build the GraphQL error envelope ``{"errors": [{"message": ...}]}``.

    One of the three http-level 400s (empty body / invalid JSON /
    missing ``query``).  Since V2-14 the engine's own errors are the
    same ``{"message": ...}`` objects, so this is no longer a second
    shape for one concept — see ``docs/plans/roadmap-v2.md``.

    Serializing a Value prints compact separators (``{"errors":[{"message":``
    with no spaces) where Python's ``json.dumps`` used ``", "`` / ``": "``;
    non-ASCII goes out as UTF-8 either way. Same JSON document,
    different whitespace.
    """
    var err = loads("{}")
    err.set("message", Value(message))
    var errors = loads("[]")
    errors.append(err)
    var payload = loads("{}")
    payload.set("errors", errors)
    return payload^


def _gql_http_cfg() raises -> PythonObject:
    """The mounted subscription tuning dict (poll/max durations in ms)."""
    var builtins = Python.import_module("builtins")
    var sys_mod = Python.import_module("sys")
    var key = PythonObject("_nova_graphql_http")
    # Every GraphQL-over-HTTP request reads this, so neither branch compiles.
    if Int(py=Python.int(builtins.hasattr(sys_mod, key))) == 0:
        var cfg = Python.dict()
        cfg["poll_ms"] = PythonObject(1000)
        cfg["max_ms"] = PythonObject(0)
        return cfg
    return builtins.getattr(sys_mod, key)


def _subscription_runtime() raises -> PythonObject:
    """The Python subscription-loop runtime ``{"run": callable}``.

    Built once per process by ``exec``-ing a small Python module into an
    isolated dict cached on ``sys._nova_graphql_sub`` (module-level Mojo
    functions cannot hold mutable state).  ``run(poll_interval_s,
    max_ms, poller, args, context, default_event)`` returns the producer
    callable handed to ``background_stream_response``.
    """
    var sys_mod = Python.import_module("sys")
    var _has = Python.evaluate("lambda m: hasattr(m, '_nova_graphql_sub')")
    if Int(py=Python.int(_has(sys_mod))) != 0:
        return sys_mod._nova_graphql_sub
    var src = String()
    src += "import json, queue, time\n"
    src += "def _emit(put, name, payload):\n"
    src += "    data = json.dumps(payload, ensure_ascii=False, default=str).encode('utf-8')\n"
    src += "    prefix = b'event: ' + str(name).encode('utf-8') + b'\\n' if name else b''\n"
    src += "    frame = prefix + b'data: ' + data + b'\\n\\n'\n"
    src += "    try:\n"
    src += "        put(frame)\n"
    src += "    except queue.Full:\n"
    src += "        raise\n"
    src += "    except Exception:\n"
    src += "        pass\n"
    src += "def _run(poll_interval_s, max_ms, poller, args, context, default_event):\n"
    src += "    def producer(put):\n"
    src += "        cursor = None\n"
    src += "        deadline = None\n"
    src += "        if max_ms > 0:\n"
    src += "            deadline = time.monotonic() + max_ms / 1000.0\n"
    src += "        while True:\n"
    src += "            try:\n"
    src += "                if deadline is not None and time.monotonic() >= deadline:\n"
    src += "                    break\n"
    src += "                batch = poller(args, context, cursor)\n"
    src += "                if batch is None:\n"
    src += "                    break\n"
    src += "                if isinstance(batch, dict):\n"
    src += "                    events = batch.get('events', [])\n"
    src += "                    if 'cursor' in batch:\n"
    src += "                        cursor = batch['cursor']\n"
    src += "                else:\n"
    src += "                    events = batch\n"
    src += "                for ev in events:\n"
    src += "                    name = default_event\n"
    src += "                    data = ev\n"
    src += "                    if isinstance(ev, dict):\n"
    src += "                        if 'event' in ev:\n"
    src += "                            name = ev['event']\n"
    src += "                        if 'data' in ev:\n"
    src += "                            data = ev['data']\n"
    src += "                    _emit(put, name, data)\n"
    src += "                time.sleep(poll_interval_s)\n"
    src += "            except queue.Full:\n"
    src += "                return\n"
    src += "            except Exception as exc:\n"
    src += "                try:\n"
    src += "                    _emit(put, 'error', {'message': str(exc)})\n"
    src += "                except Exception:\n"
    src += "                    pass\n"
    src += "                return\n"
    src += "        try:\n"
    src += "            _emit(put, 'complete', 'complete')\n"
    src += "        except Exception:\n"
    src += "            pass\n"
    src += "    return producer\n"
    var env = Python.dict()
    _ = Python.evaluate("lambda code, g: exec(code, g)")(
        PythonObject(src), env
    )
    var runtime = Python.dict()
    _ = runtime.__setitem__("run", value=env["_run"])
    sys_mod._nova_graphql_sub = runtime
    return runtime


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
        return _json_response(
            dumps(_gql_error("Empty request body")), status=400
        )

    var payload: PythonObject = Python.dict()
    try:
        payload = Python.evaluate(
            "lambda b: __import__('json').loads(b)"
        )(PythonObject(body))
    except:
        return _json_response(
            dumps(_gql_error("Invalid JSON body")), status=400
        )

    var get = Python.evaluate("lambda d, k, dv=None: d.get(k, dv)")
    var query = get(payload, PythonObject("query"))
    if query is None:
        return _json_response(
            dumps(_gql_error("Missing 'query' field")), status=400
        )

    var op_name = get(payload, PythonObject("operationName"), PythonObject(""))
    var variables = get(payload, PythonObject("variables"))

    var schema = GraphQLSchema.from_state(st)
    var context = Python.dict()
    if variables is not None:
        _ = context.__setitem__("variables", value=variables)

    # Route by operation kind: subscription documents open the SSE
    # channel below; queries/mutations keep the one-shot JSON path.
    var sub = schema.subscribe(String(query), String(op_name), context)
    var kind = String(sub["kind"])
    if kind == "ok":
        var cfg = _gql_http_cfg()
        var poll_ms = Int(py=Python.int(cfg["poll_ms"]))
        var max_ms = Int(py=Python.int(cfg["max_ms"]))
        var runtime = _subscription_runtime()
        var run = runtime["run"]
        var poll_interval_s = Float64(poll_ms) / 1000.0
        var producer = run(
            PythonObject(poll_interval_s),
            PythonObject(max_ms),
            sub["poller"],
            sub["args"],
            context,
            sub["field"],
        )
        return background_stream_response(producer, put_timeout_s=0.5)
    if kind == "error":
        var failed = loads("{}")
        failed.set("data", loads("null"))
        failed.set("errors", _py_to_value(sub["errors"]))
        return _json_response(dumps(failed), status=200)
    # The one-shot path: the envelope comes back as a Value, so it is
    # rendered by ``dumps`` — no Python serializer between a resolver
    # and the wire (V2-14).
    var envelope = schema.execute_document(
        String(query), String(op_name), context
    )
    return _json_response(dumps(envelope), status=200)


# ── Public handler ─────────────────────────────────────────────────


struct GraphQLHandler:
    """Mount a ``GraphQLSchema`` over HTTP (default ``POST /graphql``).

    One endpoint serves all three operation kinds: query / mutation
    documents return one-shot JSON, subscription documents return a
    long-lived ``text/event-stream`` (SSE) that polls the registered
    subscription field (see :meth:`GraphQLSchema.subscription`) and
    emits one ``event:``/``data:`` frame per poll result, finishing
    with an ``event: complete`` frame.

    Subscription tuning (per mount):
        *subscription_poll_ms* — interval between polls (default 1000).
        *subscription_max_ms* — server-side lifetime cap for a
        subscription stream; ``0`` (default) keeps it open until the
        poller returns ``None`` or the client disconnects.  A bounded
        value is recommended behind proxies with idle limits; the idle
        keep-alive is a blank line emitted by the background producer.

    Example:
        var schema = GraphQLSchema()
        schema.query("hello", "String", resolver_fn)
        schema.subscription("ticks", "String", tick_poller)
        var gql = GraphQLHandler(schema^)
        gql.register_routes(app)
    """

    var _state: PythonObject
    var _poll_ms: Int
    var _max_ms: Int

    def __init__(
        out self,
        var schema: GraphQLSchema,
        subscription_poll_ms: Int = 1000,
        subscription_max_ms: Int = 0,
    ) raises:
        self._state = schema.export_state()
        self._poll_ms = subscription_poll_ms
        self._max_ms = subscription_max_ms

    def register_routes(mut self, mut app: Nova, path: String = "/graphql") raises:
        """Attach the GraphQL endpoint to *app*.

        Only the POST route is registered (standard GraphQL-over-HTTP
        requests are POSTs carrying a JSON body).  Query, mutation and
        subscription documents all share it — the operation kind decides
        between a JSON payload and the SSE stream.
        """
        var sys_mod = Python.import_module("sys")
        sys_mod._nova_graphql = self._state
        var cfg = Python.dict()
        _ = cfg.__setitem__("poll_ms", value=PythonObject(self._poll_ms))
        _ = cfg.__setitem__("max_ms", value=PythonObject(self._max_ms))
        sys_mod._nova_graphql_http = cfg
        app.post(path, _gql_handler)
