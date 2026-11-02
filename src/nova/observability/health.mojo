"""Health-check endpoints for Nova — /health (liveness) and /ready (readiness).

Mirrors the Spring Boot Actuator pattern: liveness answers "is the
process alive?", readiness answers "are my dependencies available?".
Checks are registered as Python callables returning ``bool``; a
registered check may return ``(bool, detail)`` to include a
human-readable status detail.  Exceptions thrown by a check are
treated as unhealthy.

Usage::

    from nova.observability.health import (
        liveness_handler, readiness_handler,
        health_register, health_register_from_bool,
        health_status_json, health_ready_json,
    )

    health_register("db", Python.evaluate("lambda: True"))
    health_register("cache", Python.evaluate("lambda: (False, 'redis down')"))

    app.get("/health", liveness_handler)
    app.get("/ready", readiness_handler)
"""

from std.collections import List
from std.python import Python, PythonObject
from json.prelude import Value, dumps, loads

from nova.core.request import NovaRequest
from nova.http.responses import json as nova_json
from nova.http import Response


# ══════════════════════════════════════════════════════════════════════════════
# Python-backed health store
# ══════════════════════════════════════════════════════════════════════════════


def _health_store() raises -> PythonObject:
    """Get or create the health registry in ``sys._nova_health``."""
    var sys = Python.import_module("sys")
    var builtins = Python.import_module("builtins")
    var key = PythonObject("_nova_health")
    if Int(py=Python.int(builtins.hasattr(sys, key))) == 0:
        _ = builtins.setattr(sys, key, Python.dict())
    return builtins.getattr(sys, key)


def _set_dict(entry: PythonObject, key: String, value: PythonObject) raises:
    """``entry[key] = value`` via Python."""
    _ = entry.__setitem__(PythonObject(key), value=value)


def _checks() raises -> PythonObject:
    """Return the ``{name: callable}`` dict, creating it if needed."""
    var store = _health_store()
    var has_checks = Python.int(store.__contains__(PythonObject("checks")))
    if Int(py=has_checks) == 0:
        _set_dict(store, "checks", Python.dict())
    return store.__getitem__(PythonObject("checks"))


def health_register(name: String, check: PythonObject) raises:
    """Register a health check by name.

    Args:
        name: Unique check name (e.g. ``"db"``, ``"cache"``).
        check: Python callable ``() -> bool`` or
            ``() -> (bool, detail_str)``.  Invoked for readiness;
            exceptions are treated as unhealthy.
    """
    var checks = _checks()
    _ = checks.__setitem__(PythonObject(name), value=check)


def health_register_from_bool(name: String, is_healthy: Bool) raises:
    """Register a static health check from a Mojo ``Bool``."""
    var b = Python.import_module("builtins")
    var functools = Python.import_module("functools")
    # partial(bool, flag)() returns the flag: a constant callable that
    # needs no source compiled (``evaluate("lambda: True")`` would
    # recompile that string on every registration).
    var check = functools.partial(b.bool, PythonObject(is_healthy))
    health_register(name, check)


def health_clear() raises:
    """Remove all registered checks (mainly for tests)."""
    var sys = Python.import_module("sys")
    var b = Python.import_module("builtins")
    var key = PythonObject("_nova_health")
    if Int(py=Python.int(b.hasattr(sys, key))) == 1:
        _ = b.setattr(sys, key, Python.dict())


def health_check_count() raises -> Int:
    """Number of registered health checks."""
    var checks = _checks()
    return Int(py=Python.int(checks.__len__()))


def health_has_check(name: String) raises -> Bool:
    """Whether a check with the given name is registered."""
    var checks = _checks()
    return Int(py=Python.int(checks.__contains__(PythonObject(name)))) == 1


# ══════════════════════════════════════════════════════════════════════════════
# Check execution
# ══════════════════════════════════════════════════════════════════════════════


def _ready_payload() raises -> Value:
    """Run every registered check and return the readiness payload.

    Checks may return ``bool`` or ``(bool, detail_str)``.  A check that
    raises is treated as unhealthy with the exception message surfaced
    as detail.  Returns ``{"status": ..., "checks": {name: {ok, detail}}}``.

    Built as a ``json.Value`` rather than assembled by string
    concatenation. The detail used to be interpolated into the body
    verbatim, so a detail containing a quote produced bytes no JSON
    parser accepts and a backslash was silently reinterpreted as an
    escape — and "check raised: <exception message>" is a detail whose
    text nobody controls. Serializing proper values makes the endpoint's
    output JSON by construction. The dicts that used to hold these
    results within this process are gone with it: what goes on the wire
    is the only structure left.
    """
    var checks = _checks()
    # Readiness is probed constantly, and the loop below used to compile a
    # snippet *per check* — three checks came to ~236 µs a call. These are
    # the same questions asked through ordinary calls now.
    var builtins = Python.import_module("builtins")
    var names = Python.list()
    _ = names.extend(checks.keys())
    var n = Int(py=names.__len__())

    var results = loads("{}")
    var overall = True

    for i in range(n):
        var name = String(names.__getitem__(Python.int(i)))
        var check = checks.__getitem__(PythonObject(name))
        var ok = True
        var detail = ""
        try:
            # Invoke the check; a Python exception propagates as a Mojo
            # Error and is caught below — unhealthy, not fatal.
            var r = check()
            var is_tuple = Int(
                py=Python.int(builtins.isinstance(r, builtins.tuple))
            )
            if is_tuple == 1:
                detail = String(builtins.str(r.__getitem__(Python.int(1))))
                if Int(
                    py=Python.int(builtins.bool(r.__getitem__(Python.int(0))))
                ) == 0:
                    ok = False
            else:
                if Int(py=Python.int(builtins.bool(r))) == 0:
                    ok = False
        except e:
            ok = False
            detail = "check raised: " + String(e)

        if not ok:
            overall = False

        var entry = loads("{}")
        entry.set("ok", Value(ok))
        entry.set("detail", Value(detail))
        results.set(name, entry)

    var root = loads("{}")
    root.set("status", Value("ready" if overall else "unready"))
    root.set("checks", results)
    return root^


# ══════════════════════════════════════════════════════════════════════════════
# JSON builders
# ══════════════════════════════════════════════════════════════════════════════


def health_status_json() raises -> String:
    """Liveness payload — always ``{"status":"ok"}`` when this code runs."""
    return '{"status":"ok"}'


def health_ready_json() raises -> String:
    """Readiness payload with per-check detail.

    Example::

        {"status":"ready","checks":{"db":{"ok":true,"detail":""}}}
    """
    # Serializing a Value escapes everything that needs escaping. Each
    # check's name and detail used to be pasted in as-is, which made this
    # endpoint's output depend on text nobody here controls — see
    # _ready_payload().
    return dumps(_ready_payload())


# ══════════════════════════════════════════════════════════════════════════════
# Route handlers
# ══════════════════════════════════════════════════════════════════════════════


def liveness_handler(req: NovaRequest) raises -> Response:
    """GET /health — 200 when the process is alive."""
    return nova_json(health_status_json(), 200)


def readiness_handler(req: NovaRequest) raises -> Response:
    """GET /ready — 200 when all dependencies check out, 503 otherwise."""
    # One run of the checks decides the status code AND supplies the body.
    # It used to run them twice — once here, once inside the body builder —
    # paying twice for checks that hit the network, and giving the two
    # answers a chance to disagree.
    var payload = _ready_payload()
    var ready = String(payload["status"].string_value()) == "ready"
    var body = dumps(payload)
    if ready:
        return nova_json(body, 200)
    return nova_json(body, 503)


# ══════════════════════════════════════════════════════════════════════════════
# HealthRegistry (builder-style API, mirrors McpServer)
# ══════════════════════════════════════════════════════════════════════════════


struct HealthRegistry(Movable, Copyable):
    """Builder-style registry for health checks.

    Collects checks and pushes them into the shared Python store on
    ``install()`` (which happens implicitly on every register — the
    store is the single source of truth, so calling ``register()``
    is sufficient).

    Usage::

        var reg = HealthRegistry()
        reg.register("db", Python.evaluate("lambda: True"))
    """

    def __init__(out self):
        pass

    def register(mut self, name: String, check: PythonObject) raises:
        """Register a health check (same as :func:`health_register`)."""
        health_register(name, check)

    def register_bool(mut self, name: String, is_healthy: Bool) raises:
        """Register a static check from a Mojo ``Bool``."""
        health_register_from_bool(name, is_healthy)

    def count(mut self) raises -> Int:
        """Number of registered checks."""
        return health_check_count()

    def has(mut self, name: String) raises -> Bool:
        """Whether *name* is registered."""
        return health_has_check(name)
