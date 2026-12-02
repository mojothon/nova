"""Tests for the Nova DI container — registration, scoping, and
typed resolution via ``di_get_engine``.

Runs against an in-memory SQLite database so no external state
is needed.
"""

from std.python import Python, PythonObject
from std.collections import Dict, List

from nova.http import Response

from nova.di.container import (
    DIContainer, di_get_engine, di_get_config, _make_db_factory,
    di_cache_hotpath,
)
from nova.orm import Engine, SQLiteDriver, NovaModel
from nova.core.request import NovaRequest
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.app import Nova
from nova.http.responses import text
from nova.testing.client import TestClient, body_text
from nova.testing.check import check


# ── Minimal model for table-creation smoke test ────────────────

struct TestItem(NovaModel):
    var id: Int; var name: String
    def __init__(out self): self.id = 0; self.name = ""
    @staticmethod
    def table_name() -> String: return "test_items"
    def values(self) raises -> PythonObject:
        var v = Python.list(); v.append(self.name); return v
    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list(); v.append("name"); return v


# ── Helpers ────────────────────────────────────────────────────

def _is_py_none(obj: PythonObject) raises -> Bool:
    var check = Python.evaluate("lambda o: o is None")
    return Int(py=Python.int(check(obj))) == 1


def _di_middleware_for_test(
    var req: NovaRequest, pipeline: Pipeline,
) raises -> Response:
    """Minimal DI middleware for TestClient-based tests.
    Uses the sys-module singletons/scoped dicts that the test
    populates before constructing the app.
    """
    var container = DIContainer()
    container.build_scope_dict(req)
    return pipeline.next(req^)


# ── Override middleware — reads mock value from sys module ─────
# Uses sys._nova_di_override_* to pass mock values into the
# middleware without closures (Mojo 1.0b2 limitation).


def _override_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Apply request-level DI overrides from ``sys._nova_di_override_*``."""
    var sys_mod = Python.import_module("sys")
    try:
        var keys = Python.evaluate("lambda d: list(d.keys())")(
            sys_mod._nova_di_override_dict
        )
        for i in range(len(keys)):
            var k = keys[i]
            req.di_override(String(k), sys_mod._nova_di_override_dict[k])
    except:
        pass  # No overrides registered → no-op
    return pipeline.next(req^)


# ── Handler that reads DI config and returns a marker ──────────

def _lazy_scope_handler(req: NovaRequest) raises -> Response:
    """Report whether this request ever materialised a DI scope."""
    if req.di_ready():
        return text("materialised", 200)
    if req.di_overrides_ready():
        return text("overrides-materialised", 200)
    return text("unmaterialised", 200)


def _ensure_scope_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Force the scope into existence and write one key into it."""
    var di = req.di_ensure()
    _ = di.__setitem__(PythonObject("ensured"), value=PythonObject("yes"))
    return pipeline.next(req^)


def _ensured_scope_handler(req: NovaRequest) raises -> Response:
    """Read back the key written by :func:`_ensure_scope_mw`."""
    if not req.di_ready():
        return text("not-ready", 200)
    return text(String(req.di["ensured"]), 200)


def _config_marker_handler(req: NovaRequest) raises -> Response:
    """Read ``marker`` from DI config and echo it in the response body."""
    var marker = di_get_config(req.di, "marker")
    var s = String(marker)
    return text(s, 200)


def _snap_scope_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Resolve a scope through a fresh container (sys-module backed)."""
    var container = DIContainer()
    container.build_scope_dict(req)
    return pipeline.next(req^)


def _first_handler(req: NovaRequest) raises -> Response:
    var has_late = Bool(
        py=Python.evaluate("lambda d, k: k in d")(req.di, "late")
    )
    var counter = String(req.di["counter"])
    var mark = "late" if has_late else "clean"
    return text(counter + ":" + mark, 200)


def _second_handler(req: NovaRequest) raises -> Response:
    return text(String(req.di["late"]), 200)


def test_snapshot_walk_missing_config_and_per_scope_calls() raises:
    """The scoped walk snapshots before factories run; .get() is lenient.

    ``_dict_copy_calling`` takes its key snapshot *before* any factory
    executes, so a factory that registers another provider mid-walk must
    not have the newcomer resolved into the same scope — otherwise walk
    order becomes load-bearing and a factory registering a heavier
    dependency silently changes every request after it.  The newcomer
    becomes visible to the *next* scope.  Factories re-execute per
    scope (no cross-request caching of scoped values).  And
    ``di_get_config`` is ``dict.get``: a missing key reads back as
    ``None``, not a KeyError that 500s the handler.
    """
    var sys_mod = Python.import_module("sys")
    var builtins = Python.import_module("builtins")
    sys_mod._nova_di_singletons = Python.dict()
    sys_mod._nova_di_scoped = Python.dict()

    var calls = Python.list()
    builtins._nova_di_calls = calls
    var container = DIContainer()

    # The factory registers a late provider while it runs — exactly the
    # mid-walk mutation the snapshot is supposed to absorb.
    var factory = Python.evaluate(
        "lambda: ("
        "__import__('builtins')._nova_di_calls.append('call'), "
        "__import__('sys')._nova_di_scoped.__setitem__('late',"
        " lambda: 'late-value'), "
        "'counter-value')[2]"
    )
    container.register_scoped("counter", factory)

    var app = Nova()
    app.add_middleware(MiddlewareHandler(_snap_scope_mw))
    app.get("/first", _first_handler)
    app.get("/second", _second_handler)
    var client = TestClient.from_app(app)

    var resp1 = client.get("/first")
    check(
        resp1.status == 200,
        "the first scope resolves, got " + String(resp1.status),
    )
    var body1 = body_text(resp1)
    check(
        body1 == "counter-value:clean",
        "a mid-walk registration must not resolve into the same scope (got '"
        + body1 + "')",
    )
    check(
        Int(py=len(calls)) == 1,
        "the factory ran once for the first scope, got "
        + String(Int(py=len(calls))),
    )

    var resp2 = client.get("/second")
    check(resp2.status == 200, "the second scope resolves")
    check(
        body_text(resp2) == "late-value",
        "the late provider is visible to the next scope, got '"
        + body_text(resp2) + "'",
    )
    check(
        Int(py=len(calls)) == 2,
        "scoped factories re-execute per scope, got "
        + String(Int(py=len(calls))),
    )

    # di_get_config is dict.get: a missing key is None, not a 500.
    var cfg = Python.dict()
    container.register_singleton("config", cfg)
    var app2 = Nova()
    app2.add_middleware(MiddlewareHandler(_snap_scope_mw))
    app2.get("/missing", _config_marker_handler)
    var client2 = TestClient.from_app(app2)
    var resp3 = client2.get("/missing")
    check(
        resp3.status == 200,
        "a missing config key must not 500, got " + String(resp3.status),
    )
    check(
        body_text(resp3) == "None",
        "dict.get semantics: a missing key reads back as None, got '"
        + body_text(resp3) + "'",
    )

    sys_mod._nova_di_singletons = Python.dict()
    sys_mod._nova_di_scoped = Python.dict()
    print()


def main() raises:
    print("=== Nova DI Container Tests ===")
    print()

    # Install the shared hot-path lambdas (normally done by main() at
    # startup) — required by build_scope_dict / di_build_scope.
    di_cache_hotpath()

    # ── 1. Container init shares sys-module backing ─────────
    print("--- 1. Container init + sys-module sharing ---")
    var c1a = DIContainer()
    var c1b = DIContainer()
    # Both should reference the same dicts
    var sys_mod = Python.import_module("sys")
    var has_backing = False
    try:
        _ = sys_mod._nova_di_singletons
        _ = sys_mod._nova_di_scoped
        has_backing = True
    except:
        pass
    print("[OK] Sys-module backing initialized:", has_backing)
    check(has_backing, "DI backing dicts should exist in sys module")
    print()

    # ── 2. Singleton registration + read from another instance ─
    print("--- 2. Singleton registration (cross-instance) ---")
    var c2 = DIContainer()
    var config = Python.dict()
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        config, PythonObject("db_path"), PythonObject("nova.db")
    )
    c2.register_singleton("config", config)

    # Read back from new instance (shares sys-module dicts)
    var c2b = DIContainer()
    var s_keys = Python.evaluate("lambda d: list(d.keys())")(
        c2b._singletons
    )
    print("[OK] Singletons keys from fresh instance:", String(s_keys))
    check(len(s_keys) == 1, "Expected 1 singleton key")
    var cfg2 = c2b._singletons["config"]
    var path_val = String(Python.evaluate("lambda d: d['db_path']")(cfg2))
    print("[OK] Singleton 'config' → db_path:", path_val)
    check(path_val == "nova.db", "Config value mismatch")
    print()

    # ── 3. Scoped factory registration ─────────────────────
    print("--- 3. Scoped factory registration ---")
    var sqlite3 = Python.import_module("sqlite3")
    var raw_conn = sqlite3.connect(":memory:")

    var c3 = DIContainer()
    var db_factory = _make_db_factory(raw_conn, PythonObject(":memory:"))
    c3.register_scoped("db", db_factory)

    var sc_keys = Python.evaluate("lambda d: list(d.keys())")(
        c3._scoped
    )
    print("[OK] Scoped providers:", String(sc_keys))
    check(len(sc_keys) == 1, "Expected 1 scoped provider")
    print()

    # ── 4. Factory execution produces correct tuple ────────
    print("--- 4. Factory execution ---")
    var factory = c3._scoped["db"]
    var result = factory()
    print("[OK] Factory returned type:", String(
        Python.evaluate("lambda o: type(o).__name__")(result)
    ))
    var conn = result[0]
    var dbp = String(result[1])
    print("[OK] DB path:", dbp)
    check(dbp == ":memory:", "DB path mismatch")
    print()

    # ── 5. di_get_engine resolves and works ────────────────
    print("--- 5. di_get_engine + ORM round-trip ---")
    # Build a scope dict manually (same format as DI middleware)
    var scope = Python.dict()
    scope["db"] = result  # tuple (conn, db_path)

    var engine = di_get_engine(scope)
    engine.create_table[TestItem]()

    # Insert
    var item = TestItem()
    item.name = "test-item"
    var new_id = engine.save[TestItem](item)
    print("[OK] Inserted item id:", new_id)
    check(new_id == 1, "Expected id=1")

    # Read back
    var item2 = engine.find_by_id[TestItem](new_id)
    check(len(item2) > 0, "Expected to find item")
    var name = item2[1].as_text()
    print("[OK] Found item: name =", name)
    check(name == "test-item", "Name mismatch")
    print()

    # ── 6. Second scope → independent lookup ──────────────
    print("--- 6. Second scope (factory re-executes) ---")
    var factory2 = c3._scoped["db"]
    var result2 = factory2()
    var scope2 = Python.dict()
    scope2["db"] = result2
    var engine2 = di_get_engine(scope2)

    # FFI 驱动下 `di_get_engine` 用 db_path 自己建连,所以 `:memory:` 变成
    # 「每个 engine 一份」—— 第二 scope 拿到的是全新的内存库(文件库仍共享数据)。
    engine2.create_table[TestItem]()
    var item3 = engine2.find_by_id[TestItem](1)
    check(
        len(item3) == 0,
        "second scope gets its own :memory: database (FFI opens per engine)",
    )
    print("[OK] Second scope opens its own connection (FFI, :memory: per engine)")
    print()

    # Cleanup existing DI state to avoid cross-test pollution
    raw_conn.close()
    sys_mod._nova_di_singletons = Python.dict()
    sys_mod._nova_di_scoped = Python.dict()

    # ═══════════════════════════════════════════════════════════════
    #  7-10. Request-level DI override tests (TestClient integration)
    # ═══════════════════════════════════════════════════════════════

    # ── 7. di_override stores in di_overrides dict ─────────
    print("--- 7. Override middleware: config singleton override ---")
    # Register config singleton at app level via DIContainer
    var c7 = DIContainer()
    var cfg7 = Python.dict()
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        cfg7, PythonObject("marker"), PythonObject("original")
    )
    c7.register_singleton("config", cfg7)

    # Store override in sys module for the override middleware
    var override_dict7 = Python.dict()
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        override_dict7, PythonObject("config"),
        Python.dict()
    )
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        override_dict7["config"], PythonObject("marker"),
        PythonObject("overridden-by-di")
    )
    sys_mod._nova_di_override_dict = override_dict7

    var app7 = Nova()
    app7.add_middleware(MiddlewareHandler(_override_mw))
    app7.add_middleware(MiddlewareHandler(_di_middleware_for_test))
    app7.get("/marker", _config_marker_handler)

    var client7 = TestClient.from_app(app7)
    var resp7 = client7.get("/marker")
    check(resp7.status == 200, "Expected 200, got " + String(resp7.status))
    var body7 = body_text(resp7)
    print("[OK] Override middleware applied, handler received:", body7)
    check(body7 == "overridden-by-di", (
        "Expected 'overridden-by-di', got '" + body7 + "'"
    ))
    sys_mod._nova_di_override_dict = Python.dict()  # cleanup
    sys_mod._nova_di_singletons = Python.dict()
    sys_mod._nova_di_scoped = Python.dict()
    print()

    # ── 8. Override scoped factory (db → in-memory mock) ──
    print("--- 8. Override scoped factory: db → mock engine ---")
    # Set up DI with a real db factory
    var c8 = DIContainer()
    var mock_sqlite = Python.import_module("sqlite3")
    var mock_conn = mock_sqlite.connect(":memory:")
    var mock_db_factory = _make_db_factory(mock_conn, PythonObject(":memory:"))
    c8.register_scoped("db", mock_db_factory)

    # Also register a "real" factory that won't be used (overridden)
    var dummy_conn = mock_sqlite.connect(":memory:")
    var dummy_factory = _make_db_factory(
        dummy_conn, PythonObject(":memory:")
    )
    c8.register_scoped("db", dummy_factory)  # will be overridden

    # Store the correct mock in override dict
    var override_dict8 = Python.dict()
    # Execute the mock factory to get the actual tuple
    var mock_db_value = mock_db_factory()
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        override_dict8, PythonObject("db"), mock_db_value
    )
    sys_mod._nova_di_override_dict = override_dict8

    # Handler that uses the overridden engine
    def _db_handler(req: NovaRequest) raises -> Response:
        var eng = di_get_engine(req.di)
        eng.create_table[TestItem]()
        var it = TestItem()
        it.name = "override-inserted"
        var nid = eng.save[TestItem](it)
        return text(String(nid), 200)

    var app8 = Nova()
    app8.add_middleware(MiddlewareHandler(_override_mw))
    app8.add_middleware(MiddlewareHandler(_di_middleware_for_test))
    app8.get("/db", _db_handler)

    var client8 = TestClient.from_app(app8)
    var resp8 = client8.get("/db")
    check(resp8.status == 200, "Expected 200, got " + String(resp8.status))
    var body8 = body_text(resp8)
    print("[OK] Overridden db engine returned id:", body8)
    check(body8 == "1", "Expected id=1, got '" + body8 + "'")

    mock_conn.close()
    dummy_conn.close()
    sys_mod._nova_di_override_dict = Python.dict()
    sys_mod._nova_di_singletons = Python.dict()
    sys_mod._nova_di_scoped = Python.dict()
    print()

    # ── 9. New key override (key not in original scope) ────
    print("--- 9. New key: inject key not in original scope ---")
    var c9 = DIContainer()
    var cfg9 = Python.dict()
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        cfg9, PythonObject("existing"), PythonObject("yes")
    )
    c9.register_singleton("config", cfg9)

    # Override adds a brand-new DI key "injected"
    var override_dict9 = Python.dict()
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        override_dict9, PythonObject("injected"),
        PythonObject("hello-from-override")
    )
    sys_mod._nova_di_override_dict = override_dict9

    # Handler reads the injected key
    def _injected_handler(req: NovaRequest) raises -> Response:
        try:
            var val = req.di["injected"]
            return text(String(val), 200)
        except e:
            return text("key missing: " + String(e), 500)

    var app9 = Nova()
    app9.add_middleware(MiddlewareHandler(_override_mw))
    app9.add_middleware(MiddlewareHandler(_di_middleware_for_test))
    app9.get("/injected", _injected_handler)

    var client9 = TestClient.from_app(app9)
    var resp9 = client9.get("/injected")
    check(resp9.status == 200, "Expected 200, got " + String(resp9.status))
    var body9 = body_text(resp9)
    print("[OK] Injected key value:", body9)
    check(body9 == "hello-from-override", (
        "Expected 'hello-from-override', got '" + body9 + "'"
    ))
    sys_mod._nova_di_override_dict = Python.dict()
    sys_mod._nova_di_singletons = Python.dict()
    sys_mod._nova_di_scoped = Python.dict()
    print()

    # ── 10. No override = original values preserved ────────
    print("--- 10. No override: original scope values preserved ---")
    var c10 = DIContainer()
    var cfg10 = Python.dict()
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        cfg10, PythonObject("marker"), PythonObject("original-value")
    )
    c10.register_singleton("config", cfg10)

    # No override dict set — override middleware should be a no-op
    try:
        _ = Python.evaluate("lambda s: s.__delattr__('_nova_di_override_dict')")(
            sys_mod
        )
    except:
        pass

    var app10 = Nova()
    app10.add_middleware(MiddlewareHandler(_override_mw))
    app10.add_middleware(MiddlewareHandler(_di_middleware_for_test))
    app10.get("/marker", _config_marker_handler)

    var client10 = TestClient.from_app(app10)
    var resp10 = client10.get("/marker")
    check(resp10.status == 200, "Expected 200, got " + String(resp10.status))
    var body10 = body_text(resp10)
    print("[OK] Original config preserved:", body10)
    check(body10 == "original-value", (
        "Expected 'original-value', got '" + body10 + "'"
    ))
    sys_mod._nova_di_singletons = Python.dict()
    sys_mod._nova_di_scoped = Python.dict()
    print()

    # ── 11. Lazy scope: a plain request builds no dict ──────
    print("--- 11. Lazy DI scope: no Python dict until someone asks ---")
    var app11 = Nova()
    app11.get("/plain", _lazy_scope_handler)

    var client11 = TestClient.from_app(app11)
    var resp11 = client11.get("/plain")
    var body11 = body_text(resp11)
    print("[OK] Plain request scope:", body11)
    check(
        body11 == "unmaterialised",
        "a request that installs no DI must not build a Python dict (got '"
        + body11 + "')",
    )

    var app12 = Nova()
    app12.add_middleware(MiddlewareHandler(_ensure_scope_mw))
    app12.get("/ensured", _ensured_scope_handler)

    var client12 = TestClient.from_app(app12)
    var resp12 = client12.get("/ensured")
    var body12 = body_text(resp12)
    print("[OK] di_ensure() materialises on demand:", body12)
    check(
        body12 == "yes",
        "di_ensure() must build the dict and make it readable (got '"
        + body12 + "')",
    )
    print()

    # ── 13. Snapshot walk, missing config, per-scope calls ──
    print("--- 13. Snapshot walk / missing config / per-scope calls ---")
    test_snapshot_walk_missing_config_and_per_scope_calls()

    # ── Final cleanup ──────────────────────────────────────
    sys_mod._nova_di_singletons = Python.dict()
    sys_mod._nova_di_scoped = Python.dict()
    try:
        _ = Python.evaluate("lambda s: s.__delattr__('_nova_di_override_dict')")(
            sys_mod
        )
    except:
        pass

    print("=== All DI tests PASSED ===")
