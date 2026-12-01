"""Standalone benchmark target: the users CRUD load as one process.

The 0.5.0 demo app migrated to the nova-demo repo (22960e0), which left
``scripts/benchmark.sh`` phases 3-5 hitting a 404 against ``main.mojo``
(the slim kernel app only carries ``/`` and ``/health``).  This app
restores the load shape as a self-contained target:

* ``POST /api/v1/users``       — one ``INSERT`` per request (single-writer
  lock contention is the measured point, not the ORM stack).
* ``POST /api/v1/users/batch`` — one ``executemany`` per request carrying
  ``BATCH_SIZE`` rows (batched write efficiency).
* ``GET /api/v1/users``        — a fixed 64-row JSON list render (the
  serialization-throughput phase; rows are memory-built since the
  FFI driver's write-side surface is what the insert phases exercise).

Each request opens its own ``sqlite:///:memory:`` connection, so the
measured path is create-table + insert + teardown — a deliberate,
self-contained write benchmark.  Baselines recorded under this shape are
NOT comparable with the pre-migration demo numbers in
``docs/benchmarks.md`` (those include a pooled connection and the ORM
save() path); the shape change is noted in the ledger.

Usage::

    pixi run mojo build -I src scripts/bench_app.mojo -o /tmp/nova_bench \\
        -Xlinker -L.pixi/envs/default/lib -Xlinker -lpython3.14 \\
        -Xlinker -lsqlite3
    LD_LIBRARY_PATH=.pixi/envs/default/lib /tmp/nova_bench
    bash scripts/benchmark.sh
"""

from std.collections import List
from json.prelude import loads, Value
from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import json, text
from nova.orm.sqlite_ffi import SQLiteFFIDriver
from nova.orm.rowvalue import DbValue
from nova.worker import (
    is_worker_mode,
    parse_workers_arg,
    worker_count,
    cpu_count,
    spawn_workers,
    master_monitor,
)
from std.os import getenv


def hello(req: NovaRequest) raises -> Response:
    """Read-only baseline route (phase 2 of the benchmark)."""
    return text("Hello, Nova!")


def health(req: NovaRequest) raises -> Response:
    """Liveness probe."""
    return json('{"status":"ok"}')


def _db_url() -> String:
    """In-memory SQLite: zero file I/O, per-request lifetime."""
    return "sqlite:///:memory:"


def _ensure_schema(mut engine: SQLiteFFIDriver) raises:
    """Create the users table (idempotent on the per-request connection)."""
    _ = engine.execute(
        'CREATE TABLE IF NOT EXISTS "users" ('
        + '"id" INTEGER PRIMARY KEY AUTOINCREMENT, '
        + '"name" TEXT NOT NULL, "email" TEXT NOT NULL)',
        List[DbValue](),
    )


def _opt_str(obj: Value, key: String) raises -> String:
    """Optional string field: missing key reads as empty text."""
    if not obj.is_object():
        return ""
    var keys = obj.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return String(obj[key].string_value())
    return ""


def create_user(req: NovaRequest) raises -> Response:
    """Phase 3: one INSERT per request (single-writer contention)."""
    var body = loads(req.body_text())
    if not body.is_object():
        return json('{"error": "expected a JSON object"}', 422)
    var has_name = False
    var keys = body.object_keys()
    for i in range(len(keys)):
        if keys[i] == "name":
            has_name = True
    if not has_name:
        return json('{"error": "name is required"}', 422)
    var engine = SQLiteFFIDriver.connect(_db_url())
    _ensure_schema(engine)
    var params = List[DbValue]()
    params.append(DbValue.text(String(body["name"].string_value())))
    params.append(DbValue.text(_opt_str(body, "email")))
    _ = engine.execute(
        'INSERT INTO "users" ("name", "email") VALUES (?, ?)', params
    )
    return json('{"status":"created"}', 201)


def create_users_batch(req: NovaRequest) raises -> Response:
    """Phase 4: executemany over the parsed request rows."""
    var rows = loads(req.body_text())
    if not rows.is_array():
        return json('{"error": "expected a JSON array"}', 422)
    var engine = SQLiteFFIDriver.connect(_db_url())
    _ensure_schema(engine)
    var sql = 'INSERT INTO "users" ("name", "email") VALUES (?, ?)'
    var batch = List[List[DbValue]]()
    for i in range(rows.array_count()):
        var r = rows[i]
        var params = List[DbValue]()
        params.append(DbValue.text(String(r["name"].string_value())))
        params.append(DbValue.text(_opt_str(r, "email")))
        batch.append(params^)
    var n = engine.executemany(sql, batch)
    return json('{"status":"created","rows":' + String(n) + "}", 201)


def list_users(req: NovaRequest) raises -> Response:
    """Phase 5: render a fixed 64-row JSON list (serialization throughput)."""
    var out = String("[")
    for i in range(64):
        if i > 0:
            out += ","
        out += (
            '{"id":'
            + String(i + 1)
            + ',"name":"user'
            + String(i + 1)
            + '"'
            + ',"email":"u'
            + String(i + 1)
            + '@bench.local"}'
        )
    out += "]"
    return json(out)


def _build_app() raises -> Nova:
    """Routes mirror the pre-migration demo's users surface."""
    var app = Nova()
    app.get("/", hello)
    app.get("/health", health)
    app.post("/api/v1/users", create_user)
    app.post("/api/v1/users/batch", create_users_batch)
    app.get("/api/v1/users", list_users)
    return app^


def main() raises:
    var host = getenv("NOVA_HOST", "127.0.0.1")
    var port = 8080
    if getenv("NOVA_PORT", "") != "":
        port = Int(getenv("NOVA_PORT", "8080"))

    # ── Worker mode (spawned by the master) ────────────────────
    if is_worker_mode():
        var wapp = _build_app()
        wapp.run(host=host, port=port, reuse_port=True)
        return

    # ── Master mode: --workers N ───────────────────────────────
    var workers_arg = parse_workers_arg()
    if workers_arg > 0:
        var num = worker_count(workers_arg)
        print(
            "[Master] Starting with",
            num,
            "workers (CPU cores:",
            cpu_count(),
            ")",
        )
        var workers = spawn_workers(num)
        master_monitor(workers)
        return

    # ── Single-process mode ────────────────────────────────────
    var app = _build_app()
    app.run(host=host, port=port, reuse_port=True)
