# ── Agent — pipeline HTTP surface (internal) ───────────────────────────
# ``register_pipeline`` + background runs + polling for AgentPipelines.
# Split out of ``http.mojo`` (architecture debt #4: god-file cleanup).

from std.collections import List, Optional
from std.python import Python, PythonObject
from json.prelude import loads, dumps

from nova.app import Nova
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
    _agent_store,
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
# Live run records live in ``sys._nova_agent['pipeline_runs']`` (run_id ->
# dict); when SQLite persistence is enabled (``agent_init`` ``db_path``),
# each launch is recorded to ``agent_pipeline_runs`` and the terminal
# state is persisted from the worker thread, so runs survive restarts.


def _pipeline_store() raises -> PythonObject:
    """Return the name -> steps registry in ``sys._nova_agent``."""
    var store = _agent_store()
    var has_it = Python.evaluate(
        "lambda d: int('pipeline_steps' in d)"
    )(store)
    if Int(py=has_it) == 0:
        _ = Python.evaluate(
            "lambda d: d.__setitem__('pipeline_steps', {})"
        )(store)
    return Python.evaluate("lambda d: d['pipeline_steps']")(store)


def _pipeline_runs() raises -> PythonObject:
    """Return the run_id -> run-record dict in ``sys._nova_agent``."""
    var store = _agent_store()
    var has_it = Python.evaluate(
        "lambda d: int('pipeline_runs' in d)"
    )(store)
    if Int(py=has_it) == 0:
        _ = Python.evaluate(
            "lambda d: d.__setitem__('pipeline_runs', {})"
        )(store)
    return Python.evaluate("lambda d: d['pipeline_runs']")(store)


def _new_pipeline_run_id() raises -> String:
    """Mint a fresh pipeline run id (``pipeline-<12 hex chars>``)."""
    return "pipeline-" + random_hex(6)


def _pipeline_worker_fn() raises -> PythonObject:
    """Return the Python worker that executes a pipeline off-thread.

    The worker is compiled once (cached under
    ``sys._nova_agent['pipeline_worker']``).  Signature::

        worker(steps, input, run_id, created_at, db_path) -> None

    It runs the steps (sequential + parallel groups via
    ``ThreadPoolExecutor``), writes the result back to the in-memory run
    record (``sys._nova_agent['pipeline_runs'][run_id]``), and persists
    the terminal state to SQLite when ``db_path`` is non-empty.  A
    raising handler flips the record to ``failed`` and stores the error.
    """
    var store = _agent_store()
    var cached = Python.evaluate("lambda d: d.get('pipeline_worker')")(store)
    var has_cached = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is not None)")(cached))
    )
    if has_cached != 0:
        return cached
    var code = PythonObject(
        "import concurrent.futures as cf, json as j, sqlite3, datetime\n"
        "def _worker(steps, inp, run_id, created_at, db_path):\n"
        "    import sys\n"
        "    rec = sys._nova_agent['pipeline_runs'][run_id]\n"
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
    _ = Python.evaluate("lambda c, n: exec(compile(c, '<pipeline>', 'exec'), n)")(
        code, ns
    )
    var worker = ns["_worker"]
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        store, PythonObject("pipeline_worker"), worker
    )
    return worker


def _pipeline_run_json(run_id: String) raises -> String:
    """Render the live (in-memory) run record for *run_id* as JSON."""
    var runs = _pipeline_runs()
    var rec = Python.evaluate("lambda d, k: d.get(k)")(runs, PythonObject(run_id))
    var is_none = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is None)")(rec))
    )
    if is_none != 0:
        return "{}"
    return String(
        Python.evaluate(
            "lambda r: __import__('json').dumps({k: r.get(k, '') for k in "
            "['run_id','name','input','status','output','error',"
            "'created_at','updated_at']}, ensure_ascii=False, "
            "separators=(',', ':'))"
        )(rec)
    )


def _pipeline_run_row_json(row: PythonObject) raises -> String:
    """Render a persisted run row (dict from store.mojo) as JSON."""
    return String(
        Python.evaluate(
            "lambda r: __import__('json').dumps({k: r.get(k, '') for k in "
            "['run_id','name','input','status','output','error',"
            "'created_at','updated_at']}, ensure_ascii=False, "
            "separators=(',', ':'))"
        )(row)
    )


def pipeline_run_handler(req: NovaRequest) raises -> Response:
    """Answer ``POST /agent/pipeline/{name}/run`` with ``{"input": "..."}``.

    Starts the registered pipeline on a daemon thread and answers
    ``202 {run_id, status:"running", name}``; ``404`` for an unknown
    pipeline name; ``400`` for a missing/empty ``input``.  Poll
    ``GET /agent/pipeline/{name}/runs/{run_id}`` for the result.
    """
    var name = req.param("name")
    var steps = Python.evaluate("lambda d, k: d.get(k)")(
        _pipeline_store(), PythonObject(name)
    )
    var has_steps = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is not None)")(steps))
    )
    if has_steps == 0:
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
    var created_at = String(
        Python.evaluate(
            "lambda: __import__('datetime').datetime.now().isoformat()"
        )()
    )
    var rec = Python.dict()
    _ = rec.__setitem__("run_id", value=PythonObject(run_id))
    _ = rec.__setitem__("name", value=PythonObject(name))
    _ = rec.__setitem__("input", value=PythonObject(input))
    _ = rec.__setitem__("status", value=PythonObject("running"))
    _ = rec.__setitem__("output", value=PythonObject(""))
    _ = rec.__setitem__("error", value=PythonObject(""))
    _ = rec.__setitem__("created_at", value=PythonObject(created_at))
    _ = rec.__setitem__("updated_at", value=PythonObject(created_at))
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        _pipeline_runs(), PythonObject(run_id), rec
    )

    var db_path = _get_str(_agent_store(), "db_path")
    var conn = _persist_conn()
    if not _is_none(conn):
        persist_save_pipeline_run(conn, run_id, name, input, created_at)

    var worker = _pipeline_worker_fn()
    var th = Python.import_module("threading")
    var args = Python.evaluate("lambda a, b, c, d, e: (a, b, c, d, e)")(
        steps, PythonObject(input), PythonObject(run_id), PythonObject(created_at),
        PythonObject(db_path),
    )
    _ = Python.evaluate(
        "lambda th, w, a: th.Thread(target=w, args=a, daemon=True).start()"
    )(th, worker, args)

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
        py=Python.int(
            Python.evaluate("lambda d, k: int(k in d)")(runs, PythonObject(run_id))
        )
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
    var matches = Python.evaluate(
        "lambda d, n: sorted([r for r in d.values() if r['name'] == n], "
        "key=lambda r: r['created_at'], reverse=True)[:20]"
    )(runs, PythonObject(name))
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
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        _pipeline_store(), PythonObject(name), pipeline.to_python()
    )
    app.post("/agent/pipeline/{name}/run", pipeline_run_handler)
    app.get("/agent/pipeline/{name}/runs", pipeline_runs_handler)
    app.get("/agent/pipeline/{name}/runs/{run_id}", pipeline_run_status_handler)

