# ── Agent — pipeline HTTP surface (internal) ───────────────────────────
# ``register_pipeline`` + background runs + polling for AgentPipelines.
# Split out of ``http.mojo`` (architecture debt #4: god-file cleanup).

from std.collections import List, Optional
from std.python import Python, PythonObject
from json.prelude import loads, dumps

from nova.app import Nova
from nova.core.datetime import now_local_isoformat_naive
from nova.core.rand import random_hex
from nova.core.request import NovaRequest
from nova.http.responses import json as nova_json, Response

from nova.agent.agent import Agent
from nova.agent.pipeline import AgentPipeline
from nova.agent.store import (
    persist_save_pipeline_run,
    persist_update_pipeline_run,
    persist_load_pipeline_run,
    persist_list_pipeline_runs,
)
from nova.agent.http_state import (
    agent_cell,
    _get_str,
    _is_none,
    _persist_conn,
)


# ══════════════════════════════════════════════════════════════════════════════
# Pipeline HTTP surface (register_pipeline + background runs + polling)
# ══════════════════════════════════════════════════════════════════════════════
#
# A pipeline registered with ``register_pipeline(app, name, pipeline)`` can
# be launched over HTTP: ``POST /agent/pipeline/{name}/run`` starts it on a
# Python daemon thread and answers ``202 {run_id, status:"running"}``;
# ``GET /agent/pipeline/{name}/runs/{run_id}`` polls the run to completion
# (``{status, output, error, created_at, updated_at}``); ``GET
# /agent/pipeline/{name}/runs`` lists recent runs of the pipeline.
#
# Live run records live in a Python dict held by the agent cell (run_id ->
# dict); when SQLite persistence is enabled (``agent_init`` ``db_path``),
# each launch is recorded to ``agent_pipeline_runs`` and the terminal
# state is persisted from the worker thread, so runs survive restarts.


def _pipeline_store() raises -> PythonObject:
    """Return the name -> steps registry.

    Still a Python dict, and deliberately so: the pipeline worker runs in
    a ``ThreadPoolExecutor`` and writes run records back through Python,
    which cannot reach a Mojo cell.  It is *held* by the cell rather than
    parked on ``sys``.
    """
    var cell = agent_cell()
    if _is_none(cell[].obj_get("pipeline_steps")):
        cell[].obj_set("pipeline_steps", Python.dict())
    return cell[].obj_get("pipeline_steps")


def _pipeline_runs() raises -> PythonObject:
    """Return the run_id -> run-record dict (Python — see :func:`_pipeline_store`)."""
    var cell = agent_cell()
    if _is_none(cell[].obj_get("pipeline_runs")):
        cell[].obj_set("pipeline_runs", Python.dict())
    return cell[].obj_get("pipeline_runs")


comptime PIPELINE_RUNS_MAX = 200
"""In-memory run records kept per process; persistence archives the rest."""


def _cap_pipeline_runs(mut runs: PythonObject) raises:
    """Evict oldest entries once *runs* exceeds ``PIPELINE_RUNS_MAX``.

    The table only ever grew: every run inserted a record and nothing
    removed it, so a long-lived server leaked memory per pipeline run.
    Python dicts keep insertion order, so popping from the front evicts
    oldest-first; every run is persisted to SQLite anyway, so the
    memory side may drop freely.
    """
    var overflow = (
        Int(py=Python.int(runs.__len__())) - PIPELINE_RUNS_MAX
    )
    var i = 0
    while i < overflow:
        # Iterator method chain, not ``Python.evaluate``: this sits on
        # the run-launch path and the hotpath gate ratchets this file at
        # zero evaluates (dict insertion order makes ``__iter__``'s first
        # key the oldest).
        var it = runs.__iter__()
        var oldest = it.__next__()
        _ = runs.pop(oldest)
        i += 1


def _new_pipeline_run_id() raises -> String:
    """Mint a fresh pipeline run id (``pipeline-<12 hex chars>``)."""
    return "pipeline-" + random_hex(6)


def _pipeline_worker_fn() raises -> PythonObject:
    """Return the Python worker that executes a pipeline off-thread.

    The worker is compiled once (cached under
    the cell's ``pipeline_worker`` slot).  Signature::

        worker(steps, input, run_id, created_at, db_path) -> None

    It runs the steps (sequential + parallel groups via
    ``ThreadPoolExecutor``), writes the result back to the in-memory run
    record — the run dict is passed in, because a Python thread cannot
    reach the Mojo cell — and persists
    the terminal state to SQLite when ``db_path`` is non-empty.  A
    raising handler flips the record to ``failed`` and stores the error.
    """
    var cell = agent_cell()
    var cached = cell[].obj_get("pipeline_worker")
    if not _is_none(cached):
        return cached
    var code = PythonObject(
        "import concurrent.futures as cf, json as j, sqlite3, datetime\n"
        "def _worker(runs, steps, inp, run_id, created_at, db_path):\n"
        "    rec = runs[run_id]\n"
        "    cur = inp\n"
        "    status = 'completed'\n"
        "    error = ''\n"
        "    try:\n"
        "        for s in steps:\n"
        "            if s['mode'] == 'seq':\n"
        "                cur = s['handler'](cur)\n"
        "            else:\n"
        "                hs = s['handlers']\n"
        "                with cf.ThreadPoolExecutor(max_workers=len(hs)) as ex:\n"
        "                    agg = dict(zip(hs.keys(), list(ex.map(lambda h: h(cur), hs.values()))))\n"
        "                cur = j.dumps(agg, ensure_ascii=False, separators=(',', ':'))\n"
        "    except Exception as e:\n"
        "        status = 'failed'\n"
        "        error = str(e)\n"
        "    now = datetime.datetime.now().isoformat()\n"
        "    # Persist the terminal state BEFORE flipping the in-memory record,\n"
        "    # so a poller that sees 'completed' also sees the durable row.\n"
        "    if db_path:\n"
        "        try:\n"
        "            conn = sqlite3.connect(db_path, timeout=5.0, isolation_level=None)\n"
        "            conn.execute('UPDATE agent_pipeline_runs SET status=?, output=?, error=?, updated_at=? WHERE run_id=?',\n"
        "                         (status, cur, error, now, run_id))\n"
        "            conn.close()\n"
        "        except Exception:\n"
        "            pass\n"
        "    rec['status'] = status\n"
        "    rec['output'] = cur\n"
        "    rec['error'] = error\n"
        "    rec['updated_at'] = now\n"
    )
    var ns = Python.dict()
    _ = Python.import_module("builtins").exec(code, ns)
    var worker = ns["_worker"]
    cell[].obj_set("pipeline_worker", worker)
    return worker


def _run_record_json(rec: PythonObject) raises -> String:
    """Render a run record dict as compact JSON, missing keys as ``""``.

    Both the in-memory record and the persisted row are dicts with the same
    eight keys, and this used to be a compiled comprehension — once per poll
    of a run, and once per row when listing them. The keys are fixed, so the
    projection is a loop and ``json.dumps`` is a call on an imported module.
    """
    var out = Python.dict()
    for k in [
        "run_id",
        "name",
        "input",
        "status",
        "output",
        "error",
        "created_at",
        "updated_at",
    ]:
        _ = out.__setitem__(
            PythonObject(k), value=rec.get(PythonObject(k), PythonObject(""))
        )
    var json = Python.import_module("json")
    var sep = Python.list()
    _ = sep.append(PythonObject(","))
    _ = sep.append(PythonObject(":"))
    return String(
        json.dumps(
            out,
            ensure_ascii=PythonObject(False),
            separators=Python.import_module("builtins").tuple(sep),
        )
    )


def _pipeline_run_json(run_id: String) raises -> String:
    """Render the live (in-memory) run record for *run_id* as JSON."""
    var runs = _pipeline_runs()
    var rec = runs.get(PythonObject(run_id))
    if _is_none(rec):
        return "{}"
    return _run_record_json(rec)


def _pipeline_run_row_json(row: PythonObject) raises -> String:
    """Render a persisted run row (dict from store.mojo) as JSON."""
    return _run_record_json(row)


def pipeline_run_handler(req: NovaRequest) raises -> Response:
    """Answer ``POST /agent/pipeline/{name}/run`` with ``{"input": "..."}``.

    Starts the registered pipeline on a daemon thread and answers
    ``202 {run_id, status:"running", name}``; ``404`` for an unknown
    pipeline name; ``400`` for a missing/empty ``input``.  Poll
    ``GET /agent/pipeline/{name}/runs/{run_id}`` for the result.
    """
    var name = req.param("name")
    var steps = _pipeline_store().get(PythonObject(name))
    if _is_none(steps):
        return nova_json('{"error":"unknown pipeline name: ' + name + '"}', 404)

    var body_text = req.body_text()
    if body_text == "":
        return nova_json('{"error":"empty body"}', 400)
    var val = loads(body_text)
    var input = ""
    if val.is_object():
        try:
            input = val["input"].string_value()
        except:
            pass
    if input == "":
        return nova_json('{"error":"missing \\"input\\" field"}', 400)

    var run_id = _new_pipeline_run_id()
    var created_at = now_local_isoformat_naive()
    var rec = Python.dict()
    _ = rec.__setitem__("run_id", value=PythonObject(run_id))
    _ = rec.__setitem__("name", value=PythonObject(name))
    _ = rec.__setitem__("input", value=PythonObject(input))
    _ = rec.__setitem__("status", value=PythonObject("running"))
    _ = rec.__setitem__("output", value=PythonObject(""))
    _ = rec.__setitem__("error", value=PythonObject(""))
    _ = rec.__setitem__("created_at", value=PythonObject(created_at))
    _ = rec.__setitem__("updated_at", value=PythonObject(created_at))
    var runs = _pipeline_runs()
    _ = runs.__setitem__(PythonObject(run_id), value=rec)
    _cap_pipeline_runs(runs)

    var db_path = _get_str(agent_cell(), "db_path")
    var conn = _persist_conn()
    if not _is_none(conn):
        persist_save_pipeline_run(conn, run_id, name, input, created_at)

    var worker = _pipeline_worker_fn()
    var th = Python.import_module("threading")
    # ``Thread.Thread``'s ``args`` is a sequence — a Python list is one, and
    # ``_worker`` reads them positionally so order matters but the container
    # type does not.
    var args = Python.list()
    _ = args.append(_pipeline_runs())
    _ = args.append(steps)
    _ = args.append(PythonObject(input))
    _ = args.append(PythonObject(run_id))
    _ = args.append(PythonObject(created_at))
    _ = args.append(PythonObject(db_path))
    th.Thread(target=worker, args=args, daemon=PythonObject(True)).start()

    return nova_json(
        '{"run_id":"' + run_id + '","status":"running","name":"' + name + '"}', 202
    )


def pipeline_run_status_handler(req: NovaRequest) raises -> Response:
    """Answer ``GET /agent/pipeline/{name}/runs/{run_id}`` — poll a run.

    ``200 {run_id, name, input, status, output, error, created_at,
    updated_at}``; ``404`` for an unknown run id.
    """
    var run_id = req.param("run_id")
    var runs = _pipeline_runs()
    var has_rec = Int(
        py=Python.int(runs.__contains__(PythonObject(run_id)))
    )
    if has_rec != 0:
        return nova_json(_pipeline_run_json(run_id), 200)
    # Fall back to the persisted row (survived a restart / out-of-mem).
    var conn = _persist_conn()
    if not _is_none(conn):
        var row = persist_load_pipeline_run(conn, run_id)
        if not _is_none(row):
            return nova_json(_pipeline_run_row_json(row), 200)
    return nova_json('{"error":"unknown run_id"}', 404)


def pipeline_runs_handler(req: NovaRequest) raises -> Response:
    """Answer ``GET /agent/pipeline/{name}/runs`` — list recent runs.

    Newest first (up to 20).  When SQLite persistence is enabled the
    list is read from disk (survives restarts); otherwise it reflects
    the in-memory records.
    """
    var name = req.param("name")
    var conn = _persist_conn()
    if not _is_none(conn):
        var rows = persist_list_pipeline_runs(conn, name, 20)
        var arr = loads("[]")
        for i in range(len(rows)):
            arr.append(loads(_pipeline_run_row_json(rows[i])))
        return nova_json(dumps(arr), 200)
    var runs = _pipeline_runs()
    # Newest first, capped at 20. The comprehension and its ``key=lambda``
    # used to be compiled here; ``operator.itemgetter`` is the same question
    # as a call, and the cap is a loop rather than a slice.
    var b = Python.import_module("builtins")
    var operator = Python.import_module("operator")
    var vals = b.list(runs.values())
    var filtered = Python.list()
    for i in range(Int(py=vals.__len__())):
        var r = vals.__getitem__(Python.int(i))
        if String(r.__getitem__(PythonObject("name"))) == name:
            _ = filtered.append(r)
    var ordered = b.sorted(
        filtered,
        key=operator.itemgetter(PythonObject("created_at")),
        reverse=PythonObject(True),
    )
    var matches = Python.list()
    var n_total = Int(py=ordered.__len__())
    var cap = 20 if n_total > 20 else n_total
    for i in range(cap):
        _ = matches.append(ordered.__getitem__(Python.int(i)))
    var arr2 = loads("[]")
    for i in range(len(matches)):
        arr2.append(loads(_pipeline_run_row_json(matches[i])))
    return nova_json(dumps(arr2), 200)


def register_pipeline(mut app: Nova, name: String, pipeline: AgentPipeline) raises:
    """Wire a named pipeline on the ``/agent/pipeline`` HTTP surface.

    - ``POST /agent/pipeline/{name}/run`` — start a background run
      (``{"input": "..."}`` → ``202 {run_id, status:"running"}``)
    - ``GET /agent/pipeline/{name}/runs`` — list recent runs
    - ``GET /agent/pipeline/{name}/runs/{run_id}`` — poll a run's state
    """
    _ = _pipeline_store().__setitem__(
        PythonObject(name), value=pipeline.to_python()
    )
    app.post("/agent/pipeline/{name}/run", pipeline_run_handler)
    app.get("/agent/pipeline/{name}/runs", pipeline_runs_handler)
    app.get("/agent/pipeline/{name}/runs/{run_id}", pipeline_run_status_handler)

