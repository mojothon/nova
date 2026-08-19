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

from nova.core.request import NovaRequest
from nova.http.responses import json as nova_json
from flare.http import Response


# ══════════════════════════════════════════════════════════════════════════════
# Python-backed health store
# ══════════════════════════════════════════════════════════════════════════════


def _health_store() raises -> PythonObject:
    """Get or create the health registry in ``sys._nova_health``."""
    var sys = Python.import_module("sys")
    var has_it = Python.evaluate("lambda s: int(hasattr(s, '_nova_health'))")(sys)
    if Int(py=has_it) == 0:
        Python.evaluate("lambda s: setattr(s, '_nova_health', {})")(sys)
    return Python.evaluate("lambda s: s._nova_health")(sys)


def _set_dict(entry: PythonObject, key: String, value: PythonObject) raises:
    """``entry[key] = value`` via Python."""
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        entry, PythonObject(key), value
    )


def _checks() raises -> PythonObject:
    """Return the ``{name: callable}`` dict, creating it if needed."""
    var store = _health_store()
    var has_checks = Python.evaluate("lambda d: int('checks' in d)")(store)
    if Int(py=has_checks) == 0:
        _set_dict(store, "checks", Python.dict())
    return Python.evaluate("lambda d: d['checks']")(store)


def health_register(name: String, check: PythonObject) raises:
    """Register a health check by name.

    Args:
        name: Unique check name (e.g. ``"db"``, ``"cache"``).
        check: Python callable ``() -> bool`` or
            ``() -> (bool, detail_str)``.  Invoked for readiness;
            exceptions are treated as unhealthy.
    """
    var checks = _checks()
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        checks, PythonObject(name), check
    )


def health_register_from_bool(name: String, is_healthy: Bool) raises:
    """Register a static health check from a Mojo ``Bool``."""
    var flag_str = "True" if is_healthy else "False"
    var check = Python.evaluate("lambda: " + flag_str)
    health_register(name, check)


def health_clear() raises:
    """Remove all registered checks (mainly for tests)."""
    var sys = Python.import_module("sys")
    var has_it = Python.evaluate("lambda s: int(hasattr(s, '_nova_health'))")(sys)
    if Int(py=has_it) == 1:
        Python.evaluate("lambda s: setattr(s, '_nova_health', {})")(sys)


def health_check_count() raises -> Int:
    """Number of registered health checks."""
    var checks = _checks()
    return Int(py=Python.int(Python.evaluate("lambda d: len(d)")(checks)))


def health_has_check(name: String) raises -> Bool:
    """Whether a check with the given name is registered."""
    var checks = _checks()
    var has = Python.evaluate("lambda d,k: int(k in d)")(checks, PythonObject(name))
    return Int(py=has) == 1


# ══════════════════════════════════════════════════════════════════════════════
# Check execution
# ══════════════════════════════════════════════════════════════════════════════


def _run_checks() raises -> PythonObject:
    """Run all registered checks.

    Checks may return ``bool`` or ``(bool, detail_str)``.  A check that
    raises is treated as unhealthy with the exception message surfaced
    as detail.  Returns ``{overall: bool, results: {name: {ok, detail}}}``.
    """
    var checks = _checks()
    var names = Python.evaluate("lambda d: list(d.keys())")(checks)
    var n = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(names)))

    var results = Python.dict()
    var overall = True

    for i in range(n):
        var name = String(Python.evaluate("lambda l, i: l[i]")(names, Python.int(i)))
        var check = Python.evaluate("lambda d,k: d[k]")(checks, PythonObject(name))
        var ok = True
        var detail = ""
        try:
            # Invoke the check; a Python exception propagates as a Mojo
            # Error and is caught below — unhealthy, not fatal.
            var r = Python.evaluate("lambda c: c()")(check)
            var is_tuple = Int(
                py=Python.int(Python.evaluate("lambda r: int(isinstance(r, tuple))")(r))
            )
            if is_tuple == 1:
                detail = String(Python.evaluate("lambda r: str(r[1])")(r))
                if Int(
                    py=Python.int(Python.evaluate("lambda r: int(bool(r[0]))")(r))
                ) == 0:
                    ok = False
            else:
                if Int(
                    py=Python.int(Python.evaluate("lambda r: int(bool(r))")(r))
                ) == 0:
                    ok = False
        except e:
            ok = False
            detail = "check raised: " + String(e)

        if not ok:
            overall = False

        var result = Python.dict()
        _set_dict(result, "ok", Python.int(ok))
        _set_dict(result, "detail", PythonObject(detail))
        _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
            results, PythonObject(name), result
        )

    var wrapper = Python.dict()
    _set_dict(wrapper, "overall", Python.int(overall))
    _set_dict(wrapper, "results", results)
    return wrapper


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
    var state = _run_checks()
    var overall = Int(py=Python.int(Python.evaluate("lambda w: int(w['overall'])")(state)))
    var results = Python.evaluate("lambda w: w['results']")(state)

    var status_str = "ready" if overall == 1 else "unready"

    var out = String('{"status":"')
    out += status_str
    out += '","checks":{'

    var names = Python.evaluate("lambda d: list(d.keys())")(results)
    var n = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(names)))
    for i in range(n):
        var name = String(Python.evaluate("lambda l, i: l[i]")(names, Python.int(i)))
        var res = Python.evaluate("lambda d,k: d[k]")(results, PythonObject(name))
        var ok = Int(py=Python.int(Python.evaluate("lambda r: int(r['ok'])")(res)))
        var detail = String(Python.evaluate("lambda r: str(r['detail'])")(res))
        if i > 0:
            out += ","
        out += '"' + name + '":{"ok":'
        out += "true" if ok == 1 else "false"
        out += ',"detail":"' + detail + '"}'

    out += '}}'
    return out^


# ══════════════════════════════════════════════════════════════════════════════
# Route handlers
# ══════════════════════════════════════════════════════════════════════════════


def liveness_handler(req: NovaRequest) raises -> Response:
    """GET /health — 200 when the process is alive."""
    return nova_json(health_status_json(), 200)


def readiness_handler(req: NovaRequest) raises -> Response:
    """GET /ready — 200 when all dependencies check out, 503 otherwise."""
    var state = _run_checks()
    var overall = Int(py=Python.int(Python.evaluate("lambda w: int(w['overall'])")(state)))
    if overall == 1:
        return nova_json(health_ready_json(), 200)
    return nova_json(health_ready_json(), 503)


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
