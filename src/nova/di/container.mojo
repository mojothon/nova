"""DI container — application-level dependency registry.

Uses Python ``sys`` module attributes as the backing store
(same pattern as ``app.database``) so multiple copies of
``DIContainer`` share the same provider dicts.

``DIContainer`` stores singleton values and per-request factory
callables.  On each request the DI middleware calls ``build_scope_dict``
which resolves all scoped providers and returns a ``Python dict``
stored in ``NovaRequest.di``.

Usage in ``main.mojo``::

    app.di_container.value().register_scoped("db", db_factory)

Usage in handlers::

    var db = di_get_engine(req.di)
"""

from std.python import Python, PythonObject
from nova.core.request import NovaRequest
from nova.orm import Engine, SQLiteFFIDriver


def di_cache_hotpath() raises:
    """Install the shared Python lambdas used by the per-request hot path.

    Must be called once at startup (e.g. from ``main()`` after the DI
    container is configured).  Caches on the ``sys`` module:
    * ``_nova_di_keys`` — ``lambda d: list(d.keys())``
    * ``_nova_di_set``  — ``lambda d,k,v: d.__setitem__(k, v)``

    Without this, ``build_scope_dict`` recompiles both lambdas via
    ``Python.evaluate`` on every request, which dominates request
    latency under load.
    """
    var sys_mod = Python.import_module("sys")
    sys_mod._nova_di_keys = Python.evaluate("lambda d: list(d.keys())")
    sys_mod._nova_di_set = Python.evaluate(
        "lambda d,k,v: d.__setitem__(k, v)"
    )
    sys_mod._nova_di_any = Python.evaluate("lambda d: int(bool(d))")


def di_build_scope(mut req: NovaRequest) raises:
    """Populate ``req.di`` with resolved dependencies — hot path.

    Equivalent to ``DIContainer().build_scope_dict(req)`` but avoids
    reconstructing the container (and re-importing ``sys``) on every
    request.  The provider dicts and cached lambdas are read directly
    off the ``sys`` module.
    """
    var sys_mod = Python.import_module("sys")
    var set_fn = sys_mod._nova_di_set
    var any_fn = sys_mod._nova_di_any

    var result = Python.dict()

    # 1. Copy singletons — skip the keys() + len() bridge round-trips
    #    entirely when the dict is empty (the common case).
    if Int(py=any_fn(sys_mod._nova_di_singletons)) == 1:
        var keys_fn = sys_mod._nova_di_keys
        var s_keys = keys_fn(sys_mod._nova_di_singletons)
        for i in range(len(s_keys)):
            var k = s_keys[i]
            _ = set_fn(result, k, sys_mod._nova_di_singletons[k])

    # 2. Execute scoped factories (zero-arg callables)
    if Int(py=any_fn(sys_mod._nova_di_scoped)) == 1:
        var keys_fn = sys_mod._nova_di_keys
        var sc_keys = keys_fn(sys_mod._nova_di_scoped)
        for j in range(len(sc_keys)):
            var k = sc_keys[j]
            var factory = sys_mod._nova_di_scoped[k]
            var value = factory()
            _ = set_fn(result, k, value)

    # 3. Apply request-level overrides (e.g. test mocks)
    if req.di_overrides_ready() and Int(py=any_fn(req.di_overrides)) == 1:
        var keys_fn = sys_mod._nova_di_keys
        var ov_keys = keys_fn(req.di_overrides)
        for m in range(len(ov_keys)):
            var k = ov_keys[m]
            _ = set_fn(result, k, req.di_overrides[k])

    req.di_install(result)


struct DIContainer(Movable):
    """App-level registry for dependency providers.

    Backed by ``sys._nova_di_singletons`` and ``sys._nova_di_scoped``
    Python dicts so multiple struct copies share the same data.

    Hot-path note: the shared Python lambdas (``_nova_di_keys``,
    ``_nova_di_set``) are cached on the ``sys`` module by
    :func:`di_cache_hotpath` so a per-request ``build_scope_dict``
    never recompiles a lambda via ``Python.evaluate`` (a significant
    per-request cost under load).
    """

    var _singletons: PythonObject
    var _scoped: PythonObject

    def __init__(out self) raises:
        """Initialise or share existing provider dicts from sys module."""
        var sys_mod = Python.import_module("sys")
        try:
            self._singletons = sys_mod._nova_di_singletons
        except:
            self._singletons = Python.dict()
            sys_mod._nova_di_singletons = self._singletons
        try:
            self._scoped = sys_mod._nova_di_scoped
        except:
            self._scoped = Python.dict()
            sys_mod._nova_di_scoped = self._scoped

    def register_singleton(mut self, key: String, value: PythonObject) raises:
        """Store a pre-built object for every request."""
        var _set = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")
        _ = _set(self._singletons, PythonObject(key), value)

    def register_scoped(
        mut self, key: String, factory: PythonObject
    ) raises:
        """Register a per-request factory.

        ``factory`` must be a Python callable ``f() → PythonObject``.
        Called once per request.
        """
        var _set = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")
        _ = _set(self._scoped, PythonObject(key), factory)

    def build_scope_dict(
        mut self, mut req: NovaRequest
    ) raises:
        """Resolve all registered dependencies and store in ``req.di``.

        Called once per request by the DI middleware.  Mutates
        ``req.di`` in-place so ownership stays with the request.

        After resolving singletons and scoped factories, applies any
        request-level overrides from ``req.di_overrides`` (populated
        by upstream middlewares via ``req.di_override()``).
        """
        var result = Python.dict()
        var sys_mod = Python.import_module("sys")

        # Cached lambdas — installed by di_cache_hotpath() at startup.
        var keys_fn = sys_mod._nova_di_keys
        var set_fn = sys_mod._nova_di_set

        # 1. Copy singletons
        var s_keys = keys_fn(self._singletons)
        for i in range(len(s_keys)):
            var k = s_keys[i]
            _ = set_fn(result, k, self._singletons[k])

        # 2. Execute scoped factories (zero-arg callables)
        var sc_keys = keys_fn(self._scoped)
        for j in range(len(sc_keys)):
            var k = sc_keys[j]
            var factory = self._scoped[k]
            var value = factory()
            _ = set_fn(result, k, value)

        # 3. Apply request-level overrides (e.g. test mocks)
        if req.di_overrides_ready():
            var ov_keys = keys_fn(req.di_overrides)
            for m in range(len(ov_keys)):
                var k = ov_keys[m]
                _ = set_fn(result, k, req.di_overrides[k])

        req.di_install(result)


# ── Typed helper functions ────────────────────────────────────────


def di_get_engine(di: PythonObject) raises -> Engine[SQLiteFFIDriver]:
    """Reconstruct an ``Engine`` from ``di["db"]``.

    ``di["db"]`` is a Python tuple ``(connection, db_path_str)``.  The
    connection element is no longer used: the ORM now runs on the FFI
    SQLite driver, so the engine opens its own libsqlite3 connection to
    *db_path*.  Consequences: the engine no longer shares a transaction
    with whatever Python connection is in the tuple (each scope gets a
    fresh connection to the same file), and callers must link
    ``-lsqlite3``.
    """
    var entry = di["db"]
    var db_path = String(entry[1])
    return Engine.connect("sqlite:///" + db_path)


def di_get_config(di: PythonObject, key: String) raises -> PythonObject:
    """Read a config value from ``di["config"]`` (Python dict)."""
    var config = di["config"]
    var getter = Python.evaluate("lambda d,k: d.get(k)")
    return getter(config, PythonObject(key))


# ── Database provider factory ─────────────────────────────────────


def _make_db_factory(
    conn: PythonObject, db_path: PythonObject
) raises -> PythonObject:
    """Create a scoped factory ``lambda: (conn, db_path)``."""
    return Python.evaluate(
        "lambda c, p: lambda: (c, p)"
    )(conn, db_path)
