"""Pipeline orchestration tests for ``nova.agent.pipeline``.

Validates the declarative multi-step workflow:

- sequential steps compose: each step's output feeds the next input
- an empty pipeline echoes its input
- a parallel group runs handlers concurrently and aggregates
  ``{"<sub-name>": "<output>"}`` as the step output
- ``output(name)``/``step_count()``/``names()`` inspect step results
- a raising handler propagates (sequential and parallel)
"""

from std.python import Python, PythonObject

from nova.agent import AgentPipeline
from nova.agent.http_pipeline import _cap_pipeline_runs
from nova.agent.http_pipeline import _new_pipeline_run_id
from nova.agent.http_pipeline import register_pipeline
from nova.agent.http import register_agent
from nova.agent.state_cell import agent_state_reset
from nova.app import Nova
from nova.testing.client import TestClient, body_text
from nova.agent.agent import _str_to_bytes
from json.prelude import loads


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _py_strip() raises -> PythonObject:
    return Python.evaluate("lambda s: s.strip()")


def _py_lower() raises -> PythonObject:
    return Python.evaluate("lambda s: s.lower()")


def _py_raise() raises -> PythonObject:
    return Python.evaluate("lambda s: (_ for _ in ()).throw(RuntimeError('boom'))")


def _make_fan() raises -> PythonObject:
    """A parallel fan dict: two named handlers."""
    var fan = Python.dict()
    _ = fan.__setitem__("a", value=Python.evaluate("lambda s: s.upper()"))
    _ = fan.__setitem__("b", value=Python.evaluate("lambda s: s + '!'"))
    return fan


def _make_fan_raise() raises -> PythonObject:
    var fan = Python.dict()
    _ = fan.__setitem__("ok", value=Python.evaluate("lambda s: 'ok:' + s"))
    _ = fan.__setitem__("bad", value=_py_raise())
    return fan


# ══════════════════════════════════════════════════════════════════════════════
# Tests
# ══════════════════════════════════════════════════════════════════════════════


def test_empty_pipeline() raises:
    """An empty pipeline echoes its input unchanged."""
    var pipe = AgentPipeline()
    var out = pipe.run("hello")
    assert_true(out == "hello", "empty pipeline echoes input: " + out)
    var n = pipe.step_count()
    assert_true(n == 0, "no steps registered, got " + String(n))


def test_sequential_composition() raises:
    """Steps run in order; each output feeds the next input."""
    var pipe = AgentPipeline()
    pipe.add_step("clean", _py_strip())
    pipe.add_step("case", _py_lower())
    pipe.add_step(
        "wrap",
        Python.evaluate("lambda s: '[' + s"),
        description="wrap in brackets",
    )
    var out = pipe.run("  Hello  ")
    assert_true(out == "[hello", "chained output: " + out)
    assert_true(pipe.step_count() == 3, "three steps registered")
    var names = pipe.names()
    assert_true(
        String(Python.evaluate("lambda l: l[0]")(names)) == "clean",
        "first step name is clean",
    )
    assert_true(
        String(Python.evaluate("lambda l: l[2]")(names)) == "wrap",
        "third step name is wrap",
    )


def test_output_recording() raises:
    """Return each step's recorded output by name after a run."""
    var pipe = AgentPipeline()
    pipe.add_step("clean", _py_strip())
    pipe.add_step("case", _py_lower())
    _ = pipe.run("  HELLO  ")
    assert_true(
        pipe.output("clean") == "HELLO",
        "clean output: " + pipe.output("clean"),
    )
    assert_true(
        pipe.output("case") == "hello",
        "case output: " + pipe.output("case"),
    )
    assert_true(pipe.output("nope") == "", "unknown step yields empty string")


def test_parallel_group() raises:
    """A parallel group runs handlers concurrently and aggregates."""
    var pipe = AgentPipeline()
    pipe.add_parallel("fan", _make_fan())
    pipe.add_step("tail", Python.evaluate("lambda s: s + '!'"))
    var out = pipe.run("hi")
    # Step output is a JSON object {"a": "HI", "b": "hi!"}; the tail
    # appends "!" to that raw string.
    assert_true(
        out.find('{"a":"HI","b":"hi!"}') >= 0,
        "parallel group aggregated then tailed: " + out,
    )
    var fan = pipe.output("fan")
    assert_true(
        fan.find('"a":"HI"') >= 0 and fan.find('"b":"hi!"') >= 0,
        "fan recorded both sub-results: " + fan,
    )


def test_parallel_group_uses_python_dict_order() raises:
    """Aggregation preserves the dict insertion order of sub-handlers."""
    var pipe = AgentPipeline()
    pipe.add_parallel("fan", _make_fan())
    var out = pipe.run("x")
    assert_true(
        out.find('"a"') < out.find('"b"'),
        "dict insertion order preserved: " + out,
    )


def test_sequential_error_propagates() raises:
    """A raising sequential handler aborts the pipeline with the error."""
    var pipe = AgentPipeline()
    pipe.add_step("ok", Python.evaluate("lambda s: s + '!'"))
    pipe.add_step("bad", _py_raise())
    var raised = False
    try:
        _ = pipe.run("go")
    except e:
        raised = True
        assert_true(
            String(e).find("boom") >= 0,
            "error mentions the raised cause: " + String(e),
        )
    assert_true(raised, "sequential error should propagate")


def test_parallel_error_propagates() raises:
    """A raising parallel handler aborts the group with the error."""
    var pipe = AgentPipeline()
    pipe.add_parallel("fan", _make_fan_raise())
    var raised = False
    try:
        _ = pipe.run("x")
    except e:
        raised = True
        assert_true(
            String(e).find("boom") >= 0,
            "error mentions the raised cause: " + String(e),
        )
    assert_true(raised, "parallel error should propagate")


def test_run_twice_recomputes() raises:
    """Re-running recomputes every step and refreshes recorded outputs."""
    var pipe = AgentPipeline()
    pipe.add_step("clean", _py_strip())
    var first = pipe.run("  a  ")
    var second = pipe.run("  bb  ")
    assert_true(first == "a", "first run: " + first)
    assert_true(second == "bb", "second run: " + second)
    assert_true(pipe.output("clean") == "bb", "output refreshed: " + pipe.output("clean"))


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def _py_is_none(v: PythonObject) raises -> Int:
    return Int(py=Python.int(Python.evaluate("lambda v: v is None")(v)))


def test_pipeline_run_cap_is_enforced() raises:
    """The in-memory run table is capped; persistence is the archive.

    ``POST /agent/pipeline/{name}/run`` inserts one record into a
    process-lifetime dict that nothing ever shrank: a long-running
    server accumulated one entry (plus a live record dict) per run,
    forever. Persistence already archives every run, so the memory
    side may evict oldest-first once over the cap.
    """
    var runs = Python.dict()
    for i in range(305):
        _ = runs.__setitem__(
            PythonObject("run-" + String(i)),
            value=PythonObject("rec-" + String(i)),
        )
    _cap_pipeline_runs(runs)
    assert_true(
        Int(py=runs.__len__()) == 200,
        "cap not enforced: " + String(runs.__len__()),
    )
    assert_true(
        _py_is_none(runs.get(PythonObject("run-0"))) != 0,
        "oldest run survived the cap",
    )
    assert_true(
        _py_is_none(runs.get(PythonObject("run-304"))) == 0,
        "newest run was evicted by mistake",
    )
    var runs2 = Python.dict()
    _cap_pipeline_runs(runs2)
    assert_true(
        Int(py=runs2.__len__()) == 0,
        "capping an empty table must be a no-op",
    )


def test_to_python_shape_and_roundtrip() raises:
    """`to_python()` exposes the exact list[dict] backing `run` — the
    hand-off to `register_pipeline` must carry mode, description, and
    the right callable key per step."""
    var pipe = AgentPipeline()
    pipe.add_step("clean", _py_strip(), "strip whitespace")
    pipe.add_parallel("fan", _make_fan(), "fan out")

    var steps = pipe.to_python()
    var b = Python.evaluate(
        "lambda steps: (len(steps),"
        " steps[0]['name'], steps[0]['mode'], steps[0]['description'],"
        " 'handler' in steps[0], 'handlers' in steps[0],"
        " steps[1]['name'], steps[1]['mode'], steps[1]['description'],"
        " 'handler' in steps[1], 'handlers' in steps[1])"
    )(steps)
    assert_true(
        Int(py=Python.int(b.__getitem__(Python.int(0)))) == 2,
        "two step dicts",
    )
    assert_true(
        String(b.__getitem__(Python.int(1))) == "clean",
        "first step name survives",
    )
    assert_true(
        String(b.__getitem__(Python.int(2))) == "seq",
        "a sequential step is mode seq",
    )
    assert_true(
        String(b.__getitem__(Python.int(3))) == "strip whitespace",
        "the description round-trips",
    )
    assert_true(Int(py=Python.int(b.__getitem__(Python.int(4)))) == 1, "seq step carries handler")
    assert_true(Int(py=Python.int(b.__getitem__(Python.int(5)))) == 0, "seq step has no handlers key")
    assert_true(
        String(b.__getitem__(Python.int(6))) == "fan",
        "second step name survives",
    )
    assert_true(
        String(b.__getitem__(Python.int(7))) == "parallel",
        "a group is mode parallel",
    )
    assert_true(
        String(b.__getitem__(Python.int(8))) == "fan out",
        "the group description round-trips",
    )
    assert_true(Int(py=Python.int(b.__getitem__(Python.int(9)))) == 0, "parallel step has no handler key")
    assert_true(Int(py=Python.int(b.__getitem__(Python.int(10)))) == 1, "parallel step carries handlers")

    # The exposed callables are live: a rebuilt pipeline over the same
    # handler objects computes the same answer.
    var pipe2 = AgentPipeline()
    var steps2 = pipe.to_python()
    var clean_handler = Python.evaluate("lambda steps: steps[0]['handler']")(steps2)
    pipe2.add_step("clean", clean_handler)
    assert_true(
        pipe2.run("  X  ") == "X",
        "the exposed handler still computes",
    )





def test_http_pipeline_guards() raises:
    """The run/status/list HTTP guards carry four contracts.

    An empty body is 400 (a ``==``→``!=`` flip feeds ``loads(\"\")``
    and the run would start with garbage); a body without
    ``input`` is 400 (a flip would run the pipeline with an empty
    input and answer 200); a KNOWN run id polls as 200 from memory
    (the ``has_rec`` guard flip makes every in-memory run 404);
    and ``/runs`` lists only THAT pipeline's records (the name
    filter flip swaps in every other pipeline's runs).
    """
    agent_state_reset()
    var app = Nova()
    register_agent(app)
    var pipe = AgentPipeline()
    pipe.add_step("clean", _py_strip())
    var other = AgentPipeline()
    other.add_step("lower", _py_lower())
    register_pipeline(app, "alpha", pipe)
    register_pipeline(app, "beta", other)
    var client = TestClient.from_app(app)

    # 1. empty body → 400
    var r0 = client.post("/agent/pipeline/alpha/run", body=_str_to_bytes(""))
    assert_true(r0.status == 400, "empty body → 400, got " + String(r0.status))
    assert_true(
        body_text(r0).startswith(
            '{"error"',
        ),
        "empty body error envelope: " + body_text(r0),
    )

    # 2. body without input → 400
    var r1 = client.post("/agent/pipeline/alpha/run", body=_str_to_bytes('{"other":1}'))
    assert_true(r1.status == 400, "missing input → 400, got " + String(r1.status))
    assert_true(
        body_text(r1).startswith(
            '{"error"',
        ),
        "missing input error envelope: " + body_text(r1),
    )

    # an unknown pipeline name and an unknown run id name their fault
    var rn = client.post("/agent/pipeline/ghost/run", body=_str_to_bytes('{"input":"x"}'))
    assert_true(rn.status == 404, "unknown pipeline → 404, got " + String(rn.status))
    assert_true(
        body_text(rn).startswith(
            '{"error"',
        ),
        "unknown pipeline error envelope: " + body_text(rn),
    )
    var ru = client.get("/agent/pipeline/alpha/runs/nope-123")
    assert_true(ru.status == 404, "unknown run_id → 404, got " + String(ru.status))
    assert_true(
        body_text(ru).startswith(
            '{"error"',
        ),
        "unknown run_id error envelope: " + body_text(ru),
    )

    # the run id minter carries its prefix
    var minted = _new_pipeline_run_id()
    assert_true(
        minted.startswith("pipeline-"),
        "the run id minter carries its prefix: " + minted,
    )

    # 3. real run → 202, then the run id polls 200 from memory
    var r2 = client.post("/agent/pipeline/alpha/run", body=_str_to_bytes('{"input":"  hi  "}'))
    assert_true(r2.status == 202, "run → 202, got " + String(r2.status))
    var run_name = _json_field(body_text(r2), "run_id")
    var r3 = client.get("/agent/pipeline/alpha/runs/" + run_name)
    assert_true(
        r3.status == 200,
        "in-memory run polls 200, got " + String(r3.status) + " body=" + body_text(r3),
    )

    # 4. /runs filters by pipeline name — beta's list has no alpha run
    var r4 = client.post("/agent/pipeline/beta/run", body=_str_to_bytes('{"input":"X"}'))
    assert_true(r4.status == 202, "beta run → 202, got " + String(r4.status))
    var la = client.get("/agent/pipeline/alpha/runs")
    var lb = client.get("/agent/pipeline/beta/runs")
    assert_true(la.status == 200 and lb.status == 200, "both lists poll 200")
    var la_text = body_text(la)
    assert_true(
        la_text.find('"name":"alpha"') >= 0,
        "alpha's list carries its own run: " + la_text,
    )
    assert_true(
        la_text.find('"name":"beta"') < 0,
        "alpha's list must not carry beta runs: " + la_text,
    )
    var lb_text = body_text(lb)
    assert_true(
        lb_text.find('"name":"beta"') >= 0 and lb_text.find('"name":"alpha"') < 0,
        "beta's list is beta-only: " + lb_text,
    )

def _json_field(text: String, key: String) raises -> String:
    var val = loads(text)
    return val[key].string_value()


def main() raises:
    test_empty_pipeline()
    print("  PASS test_empty_pipeline")
    test_sequential_composition()
    print("  PASS test_sequential_composition")
    test_output_recording()
    print("  PASS test_output_recording")
    test_parallel_group()
    print("  PASS test_parallel_group")
    test_parallel_group_uses_python_dict_order()
    print("  PASS test_parallel_group_uses_python_dict_order")
    test_sequential_error_propagates()
    print("  PASS test_sequential_error_propagates")
    test_parallel_error_propagates()
    print("  PASS test_parallel_error_propagates")
    test_run_twice_recomputes()
    print("  PASS test_run_twice_recomputes")
    test_pipeline_run_cap_is_enforced()
    test_http_pipeline_guards()
    test_to_python_shape_and_roundtrip()
    print("  PASS test_pipeline_run_cap_is_enforced")
    print("test_agent_pipeline: PASS (9 tests)")
