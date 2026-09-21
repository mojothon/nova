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

from std.ffi import external_call
from std.memory import Pointer, stack_allocation
from std.python import Python, PythonObject
from nova.core.request import NovaRequest
from nova.orm import Engine, SQLiteFFIDriver


# ── Dict plumbing ────────────────────────────────────────────────────────────
#
# Resolving a DI scope used to walk a dict the slow way: build a Python
# list of its keys, then subscript the dict once per key.  That is 1 list
# allocation plus 2N Python calls per scope, and it ran on every request.
# ``PyDict_Next`` walks the table in place and hands back borrowed
# key/value pointers, so a copy is one C call per item and nothing else.


def _zero_slot(slot: Pointer[UInt8, MutUntrackedOrigin]):
    """Zero an 8-byte C out-parameter slot in place."""
    for i in range(8):
        slot.unsafe_offset(i).unsafe_write(copy=UInt8(0))


def _read_u64_slot(slot: Pointer[UInt8, MutUntrackedOrigin]) -> UInt64:
    """Read an 8-byte native value back out of a C out-parameter slot."""
    var v: UInt64 = 0
    for i in range(8):
        v |= UInt64(Int(slot.unsafe_offset(i).unsafe_load())) << UInt64(8 * i)
    return v


def _dict_next(
    d: PythonObject,
    pos: Pointer[UInt8, MutUntrackedOrigin],
    key: Pointer[UInt8, MutUntrackedOrigin],
    value: Pointer[UInt8, MutUntrackedOrigin],
) -> Int32:
    """One ``PyDict_Next`` step; borrowed key/value land in the slots."""
    return external_call["PyDict_Next", Int32](
        d,
        pos.unsafe_bitcast[NoneType](),
        key.unsafe_bitcast[NoneType](),
        value.unsafe_bitcast[NoneType](),
    )


def _dict_set_raw(dst: PythonObject, key: UInt64, value: UInt64) -> Int32:
    """``dst[key] = value`` for raw ``PyObject*`` pairs."""
    return external_call["PyDict_SetItem", Int32](dst, key, value)


def _dict_set(
    dst: PythonObject, key: PythonObject, value: PythonObject
) raises -> Int32:
    """``dst[key] = value``."""
    return external_call["PyDict_SetItem", Int32](dst, key, value)


def _dict_keys(d: PythonObject) raises -> PythonObject:
    """Snapshot a dict's keys as a Python list.

    ``list(d)`` yields the keys, and ``list`` is a ``builtins`` attribute
    rather than a compiled lambda.  Used only where a snapshot is
    semantically required — the scoped walk, because factories run
    arbitrary Python that may register more providers mid-walk.
    """
    return Python.import_module("builtins").list(d)


def _dict_copy_into(dst: PythonObject, src: PythonObject) raises -> Int:
    """Copy every item of *src* into *dst*, in place, via ``PyDict_Next``.

    An empty *src* costs exactly one C call, which is why the callers no
    longer need a "is it empty?" guard.
    """
    var pos = stack_allocation[8, UInt8]()
    var key = stack_allocation[8, UInt8]()
    var value = stack_allocation[8, UInt8]()
    _zero_slot(pos)
    var n = 0
    var more = _dict_next(src, pos, key, value)
    while more != 0:
        _ = _dict_set_raw(
            dst, _read_u64_slot(key), _read_u64_slot(value)
        )
        n += 1
        more = _dict_next(src, pos, key, value)
    return n


def _dict_copy_calling(dst: PythonObject, src: PythonObject) raises -> Int:
    """Call each zero-arg factory in *src* and store the result in *dst*.

    The key list is a snapshot taken *before* any factory runs, so a
    factory that registers another provider cannot disturb this walk.
    Values are read as ``PythonObject`` rather than raw pointers because
    they have to be *called*, and a bare ``PyObject*`` cannot be wrapped
    back into a ``PythonObject``.
    """
    var keys = _dict_keys(src)
    var n = 0
    for i in range(len(keys)):
        var k = keys[i]
        var factory = src[k]
        var value = factory()
        _ = _dict_set(dst, k, value)
        n += 1
    return n


def di_cache_hotpath() raises:
    """Install the shared Python callables used by the per-request hot path.

    Must be called once at startup (e.g. from ``main()`` after the DI
    container is configured).  Caches on the ``sys`` module:
    * ``_nova_di_keys`` — ``builtins.list``, so ``keys(d)`` is ``list(d)``
    * ``_nova_di_set``  — ``operator.setitem``, i.e. ``set(d, k, v)``
    * ``_nova_di_any``  — ``builtins.bool``, i.e. ``bool(d)``

    These are plain ``builtins``/``operator`` attributes, so installing
    them compiles nothing.  The resolution paths in this module no
    longer depend on them at all — they walk dicts through
    ``PyDict_Next`` — but the names stay installed for callers that
    cached them in earlier releases.
    """
    var sys_mod = Python.import_module("sys")
    var builtins = Python.import_module("builtins")
    sys_mod._nova_di_keys = builtins.list
    sys_mod._nova_di_set = Python.import_module("operator").setitem
    sys_mod._nova_di_any = builtins.bool


def di_build_scope(mut req: NovaRequest) raises:
    """Populate ``req.di`` with resolved dependencies — hot path.

    Equivalent to ``DIContainer().build_scope_dict(req)`` but avoids
    reconstructing the container (and re-importing ``sys``) on every
    request.  The provider dicts and cached lambdas are read directly
    off the ``sys`` module.
    """
    var sys_mod = Python.import_module("sys")
    var result = Python.dict()

    # 1. Copy singletons — one ``PyDict_Next`` walk, no key list and no
    #    per-key subscript.  The empty case (the common one) costs a
    #    single C call, so there is no "is it empty?" guard to short-cut.
    _ = _dict_copy_into(result, sys_mod._nova_di_singletons)

    # 2. Execute scoped factories (zero-arg callables)
    _ = _dict_copy_calling(result, sys_mod._nova_di_scoped)

    # 3. Apply request-level overrides (e.g. test mocks)
    if req.di_overrides_ready():
        _ = _dict_copy_into(result, req.di_overrides)

    req.di_install(result)


struct DIContainer(Movable):
    """App-level registry for dependency providers.

    Backed by ``sys._nova_di_singletons`` and ``sys._nova_di_scoped``
    Python dicts so multiple struct copies share the same data.

    Hot-path note: ``build_scope_dict`` resolves a scope by walking the
    provider dicts with ``PyDict_Next``, so no lambda is compiled and no
    key list is built per request.  :func:`di_cache_hotpath` still
    installs ``_nova_di_keys`` / ``_nova_di_set`` / ``_nova_di_any`` for
    callers that cached them, but this module no longer reads them.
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
        self._singletons[PythonObject(key)] = value

    def register_scoped(
        mut self, key: String, factory: PythonObject
    ) raises:
        """Register a per-request factory.

        ``factory`` must be a Python callable ``f() → PythonObject``.
        Called once per request.
        """
        self._scoped[PythonObject(key)] = factory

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

        # Same three steps as :func:`di_build_scope`; see the dict
        # plumbing above for why neither walk builds a key list.
        _ = _dict_copy_into(result, self._singletons)
        _ = _dict_copy_calling(result, self._scoped)
        if req.di_overrides_ready():
            _ = _dict_copy_into(result, req.di_overrides)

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
    """Read a config value from ``di["config"]`` (Python dict).

    ``dict.get`` is a bound builtin method, so this is one attribute
    lookup and one call — the handler path used to compile
    ``lambda d,k: d.get(k)`` on every config read.
    """
    return di["config"].get(PythonObject(key))


# ── Database provider factory ─────────────────────────────────────


def _make_db_factory(
    conn: PythonObject, db_path: PythonObject
) raises -> PythonObject:
    """Create a scoped factory ``lambda: (conn, db_path)``.

    ``functools.partial(builtins.tuple, [conn, db_path])`` is a zero-arg
    callable that returns a real Python ``tuple``, which is what
    :func:`di_get_engine` expects from ``di["db"]``.  Partial application
    of a ``builtins`` attribute costs nothing to compile, where the
    nested ``lambda c, p: lambda: (c, p)`` did.
    """
    var pair = Python.list()
    _ = pair.append(conn)
    _ = pair.append(db_path)
    var builtins = Python.import_module("builtins")
    var functools = Python.import_module("functools")
    return functools.partial(builtins.tuple, pair)
