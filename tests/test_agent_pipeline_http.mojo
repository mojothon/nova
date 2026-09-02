"""HTTP tests for the Agent Pipeline surface (src/nova/agent/http.mojo).

No LLM / MCP mock servers needed — pipeline handlers are plain Python
callables, so this file drives ``register_pipeline`` + the
``/agent/pipeline/{name}`` endpoints purely through Nova's in-process
TestClient:

- ``POST /agent/pipeline/{name}/run`` launches a background (daemon)
  run and answers ``202 {run_id, status:"running"}``
- ``GET /agent/pipeline/{name}/runs/{run_id}`` polls a run's state
- ``GET /agent/pipeline/{name}/runs`` lists recent runs of a pipeline

Validates:
- sequential pipeline runs to completion (output + status transitions)
- parallel group aggregation (compact JSON, key order preserved)
- raising handler propagates to ``failed`` with the error string
- unknown pipeline name → 404; missing input → 400
- run listing (newest first, includes the launched run)
- SQLite durability: a completed run survives a simulated restart
"""

from std.collections import List
from std.python import Python, PythonObject
from json.prelude import loads

from nova.app import Nova
from nova.agent import AgentPipeline, register_pipeline
from nova.agent.http import _agent_store
from nova.agent.agent import _str_to_bytes
from nova.testing.client import TestClient, body_text


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def _set_sys(key: String, value: PythonObject) raises:
    var sys = Python.import_module("sys")
    Python.evaluate("lambda s, k, v: s.__setattr__(k, v)")(
        sys, PythonObject(key), value
    )


def _reset_stores() raises:
    """Simulate a restart: fresh in-process stores (empty dicts)."""
    var sys = Python.import_module("sys")
    Python.evaluate("lambda s: setattr(s, '_nova_agent', {})")(sys)
    Python.evaluate("lambda s: setattr(s, '_nova_agent_approvals', {})")(sys)


def _remove_if_exists(path: String) raises:
    Python.evaluate(
        "lambda p: __import__('os').remove(p)"
        " if __import__('os').path.exists(p) else None"
    )(PythonObject(path))


def _json_field(text: String, key: String) raises -> String:
    var val = loads(text)
    return val[key].string_value()


def _poll_run(
    mut client: TestClient, name: String, run_id: String, max_ms: Int = 5000
) raises -> String:
    """Poll a run's status endpoint until it leaves ``running``."""
    var elapsed = 0
    var text = ""
    while elapsed < max_ms:
        var resp = client.get("/agent/pipeline/" + name + "/runs/" + run_id)
        text = body_text(resp)
        if text.find('"status":"running"') < 0:
            return text
        var time = Python.import_module("time")
        _ = time.sleep(0.05)
        elapsed += 50
    return text


def _build_seq_pipeline() raises -> AgentPipeline:
    """A pipeline: strip → upper → append '!', 3 sequential steps."""
    var pipe = AgentPipeline()
    pipe.add_step("clean", Python.evaluate("lambda s: s.strip()"))
    pipe.add_step("upper", Python.evaluate("lambda s: s.upper()"))
    pipe.add_step("bang", Python.evaluate("lambda s: s + '!'"))
    return pipe^


def _build_parallel_pipeline() raises -> AgentPipeline:
    """A pipeline with one parallel group (a: upper, b: append '!')."""
    var pipe = AgentPipeline()
    var fans = Python.dict()
    _ = fans.__setitem__("a", value=Python.evaluate("lambda s: s.upper()"))
    _ = fans.__setitem__("b", value=Python.evaluate("lambda s: s + '!'"))
    pipe.add_parallel("fans", fans)
    return pipe^


# ══════════════════════════════════════════════════════════════════════════════
# Tests
# ══════════════════════════════════════════════════════════════════════════════


def test_pipeline_http_sequential() raises:
    """POST run → 202 running → poll → completed with the composed output."""
    _reset_stores()
    var app = Nova()
    var pipe = _build_seq_pipeline()
    register_pipeline(app, "seq", pipe)
    var client = TestClient.from_app(app)

    var r = client.post(
        "/agent/pipeline/seq/run", body=_str_to_bytes('{"input":"  hello  "}')
    )
    var t = body_text(r)
    assert_true(t.find('"status":"running"') >= 0, "202 running body: " + t)
    var run_id = _json_field(t, "run_id")

    var done = _poll_run(client, "seq", run_id)
    assert_true(done.find('"status":"completed"') >= 0, "completed: " + done)
    assert_true(done.find('"output":"HELLO!"') >= 0, "composed output: " + done)
    assert_true(done.find('"name":"seq"') >= 0, "name echoed: " + done)


def test_pipeline_http_parallel() raises:
    """Parallel group aggregates to compact JSON with key order preserved."""
    _reset_stores()
    var app = Nova()
    var pipe = _build_parallel_pipeline()
    register_pipeline(app, "para", pipe)
    var client = TestClient.from_app(app)

    var r = client.post(
        "/agent/pipeline/para/run", body=_str_to_bytes('{"input":"hi"}')
    )
    var run_id = _json_field(body_text(r), "run_id")
    var done = _poll_run(client, "para", run_id)
    assert_true(done.find('"status":"completed"') >= 0, "completed: " + done)
    assert_true(done.find('"output":"{\\"a\\":\\"HI\\",\\"b\\":\\"hi!\\"}"') >= 0, "agg: " + done)


def test_pipeline_http_error() raises:
    """A raising handler flips the run to failed and stores the error."""
    _reset_stores()
    var app = Nova()
    var pipe = AgentPipeline()
    pipe.add_step("ok", Python.evaluate("lambda s: s + 'x'"))
    pipe.add_step("boom", Python.evaluate("lambda s: 1 // 0"))
    register_pipeline(app, "boom", pipe)
    var client = TestClient.from_app(app)

    var r = client.post(
        "/agent/pipeline/boom/run", body=_str_to_bytes('{"input":"in"}')
    )
    var run_id = _json_field(body_text(r), "run_id")
    var done = _poll_run(client, "boom", run_id)
    assert_true(done.find('"status":"failed"') >= 0, "failed: " + done)
    assert_true(done.find('"error":"') >= 0, "error present: " + done)


def test_pipeline_http_validation() raises:
    """404 for unknown pipeline; 400 for missing/empty input."""
    _reset_stores()
    var app = Nova()
    var pipe = _build_seq_pipeline()
    register_pipeline(app, "seq", pipe)
    var client = TestClient.from_app(app)

    var r404 = client.post(
        "/agent/pipeline/nope/run", body=_str_to_bytes('{"input":"x"}')
    )
    assert_true(body_text(r404).find("unknown pipeline") >= 0, "404 body: " + body_text(r404))

    var r400 = client.post("/agent/pipeline/seq/run", body=_str_to_bytes("{}"))
    assert_true(body_text(r400).find('missing \\"input\\"') >= 0, "400 body: " + body_text(r400))

    var r404b = client.get("/agent/pipeline/seq/runs/nope-run")
    assert_true(body_text(r404b).find("unknown run_id") >= 0, "404 run: " + body_text(r404b))


def test_pipeline_http_list() raises:
    """GET /agent/pipeline/{name}/runs lists runs newest first."""
    _reset_stores()
    var app = Nova()
    var pipe = _build_seq_pipeline()
    register_pipeline(app, "seq", pipe)
    var client = TestClient.from_app(app)

    var r1 = client.post(
        "/agent/pipeline/seq/run", body=_str_to_bytes('{"input":"one"}')
    )
    var id1 = _json_field(body_text(r1), "run_id")
    _ = _poll_run(client, "seq", id1)
    var r2 = client.post(
        "/agent/pipeline/seq/run", body=_str_to_bytes('{"input":"two"}')
    )
    var id2 = _json_field(body_text(r2), "run_id")
    _ = _poll_run(client, "seq", id2)

    var list_resp = client.get("/agent/pipeline/seq/runs")
    var lt = body_text(list_resp)
    assert_true(lt.find(id1) >= 0, "list has first run: " + lt)
    assert_true(lt.find(id2) >= 0, "list has second run: " + lt)
    assert_true(lt.find(id2) < lt.find(id1), "newest first: " + lt)


def test_pipeline_http_persist_recovery() raises:
    """A completed run survives a restart (SQLite-backed pipeline_runs)."""
    _reset_stores()
    var db = "/tmp/nova_pipeline_http_test.db"
    _remove_if_exists(db)
    var app = Nova()
    var pipe = _build_seq_pipeline()
    register_pipeline(app, "seq", pipe)
    var store = _agent_store()
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        store, PythonObject("db_path"), PythonObject(db)
    )
    var client = TestClient.from_app(app)

    var r = client.post(
        "/agent/pipeline/seq/run", body=_str_to_bytes('{"input":" persist  "}')
    )
    var run_id = _json_field(body_text(r), "run_id")
    var done = _poll_run(client, "seq", run_id)
    assert_true(done.find('"status":"completed"') >= 0, "completed pre-restart: " + done)

    # Simulate restart: fresh stores + fresh app; re-register the pipeline.
    _reset_stores()
    var app2 = Nova()
    var pipe2 = _build_seq_pipeline()
    register_pipeline(app2, "seq", pipe2)
    var store2 = _agent_store()
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        store2, PythonObject("db_path"), PythonObject(db)
    )
    var client2 = TestClient.from_app(app2)

    var r2 = client2.get("/agent/pipeline/seq/runs/" + run_id)
    var t2 = body_text(r2)
    assert_true(t2.find('"status":"completed"') >= 0, "completed post-restart: " + t2)
    assert_true(t2.find('"output":"PERSIST!"') >= 0, "output post-restart: " + t2)

    var rl = client2.get("/agent/pipeline/seq/runs")
    assert_true(body_text(rl).find(run_id) >= 0, "list post-restart: " + body_text(rl))

    _remove_if_exists(db)


def main() raises:
    try:
        test_pipeline_http_sequential()
        print("test_agent_pipeline_http: PASS (sequential background run)")
        test_pipeline_http_parallel()
        print("test_agent_pipeline_http: PASS (parallel aggregation)")
        test_pipeline_http_error()
        print("test_agent_pipeline_http: PASS (error propagation)")
        test_pipeline_http_validation()
        print("test_agent_pipeline_http: PASS (validation)")
        test_pipeline_http_list()
        print("test_agent_pipeline_http: PASS (run listing)")
        test_pipeline_http_persist_recovery()
        print("test_agent_pipeline_http: PASS (persist recovery)")
    except e:
        print("test_agent_pipeline_http: FAIL — " + String(e))
        raise Error("test_agent_pipeline_http FAILED")
