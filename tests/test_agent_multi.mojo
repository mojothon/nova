"""Multi-agent orchestration tests for ``nova.agent.multi``.

Validates the decompose -> parallel-execute -> aggregate pipeline:

- registering sub-agents and inspecting count/names
- default fan-out: every sub-agent receives the same task
- ``split_task_planner``: task segments map 1:1 to sub-agents
- concurrent execution (wall-clock shorter than serial sleep sum)
- default JSON aggregator vs ``text_concat_aggregator`` vs custom
- error propagation from a raising sub-agent
- re-running recomputes and refreshes inspected results
"""

from std.collections import Optional
from std.python import Python, PythonObject

from nova.agent import (
    MultiAgentOrchestrator,
    split_task_planner,
    text_concat_aggregator,
)


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _now_ms() raises -> Int:
    """Epoch milliseconds via Python's time module (for timing checks)."""
    var v = Python.evaluate("int(__import__('time').time() * 1000)")
    return Int(py=v)


def _py_upper() raises -> PythonObject:
    return Python.evaluate("lambda s: s.upper()")


def _py_bang() raises -> PythonObject:
    return Python.evaluate("lambda s: s + '!'")


def _py_sleep_upper() raises -> PythonObject:
    return Python.evaluate(
        "lambda s: (__import__('time').sleep(0.2), s.upper())[1]"
    )


def _py_raise() raises -> PythonObject:
    return Python.evaluate("lambda s: (_ for _ in ()).throw(RuntimeError('boom'))")


def _make_orch() raises -> MultiAgentOrchestrator:
    var orch = MultiAgentOrchestrator()
    orch.register("alpha", _py_upper())
    orch.register("beta", _py_bang())
    return orch^


# ══════════════════════════════════════════════════════════════════════════════
# Tests
# ══════════════════════════════════════════════════════════════════════════════


def test_empty_no_subagents() raises:
    """With no sub-agents the aggregate is an empty JSON object."""
    var orch = MultiAgentOrchestrator()
    var out = orch.run("x")
    assert_true(out == "{}", "empty aggregate json: " + out)
    var n = orch.subagent_count()
    assert_true(n == 0, "no sub-agents registered, got " + String(n))


def test_register_count_names() raises:
    """Registration preserves order and exposes count/names."""
    var orch = _make_orch()
    assert_true(orch.subagent_count() == 2, "two sub-agents registered")
    var names = orch.subagent_names()
    assert_true(
        String(Python.evaluate("lambda l: l[0]")(names)) == "alpha",
        "first sub-agent is alpha",
    )
    assert_true(
        String(Python.evaluate("lambda l: l[1]")(names)) == "beta",
        "second sub-agent is beta",
    )
    var py = orch.to_python()
    assert_true(
        String(Python.evaluate("lambda d: d['alpha']['description']")(py)) == "",
        "description defaults to empty",
    )


def test_fan_out_default() raises:
    """Without a planner every sub-agent gets the same task; JSON aggregate."""
    var orch = _make_orch()
    var out = orch.run("hi")
    assert_true(
        out.find('"alpha":"HI"') >= 0 and out.find('"beta":"hi!"') >= 0,
        "both sub-agent outputs in aggregate: " + out,
    )
    var plan = orch.decomposed()
    assert_true(
        String(Python.evaluate("lambda d: d['alpha']")(plan)) == "hi",
        "alpha received the full task",
    )
    assert_true(
        String(Python.evaluate("lambda d: d['beta']")(plan)) == "hi",
        "beta received the full task",
    )


def test_split_planner_decompose() raises:
    """Split_task_planner maps task segments 1:1 to sub-agents."""
    var orch = MultiAgentOrchestrator(planner=split_task_planner("\n"))
    orch.register("a", _py_upper())
    orch.register("b", _py_bang())
    var plan = orch.decompose("one\ntwo")
    assert_true(
        String(Python.evaluate("lambda d: d['a']")(plan)) == "one",
        "segment 0 -> sub-agent a: " + String(Python.evaluate("lambda d: d['a']")(plan)),
    )
    assert_true(
        String(Python.evaluate("lambda d: d['b']")(plan)) == "two",
        "segment 1 -> sub-agent b",
    )


def test_run_decomposed() raises:
    """Full run with a planner: each sub-agent only sees its own segment."""
    var orch = MultiAgentOrchestrator(planner=split_task_planner("\n"))
    orch.register("a", _py_upper())
    orch.register("b", _py_bang())
    var out = orch.run("one\ntwo")
    assert_true(
        out.find('"a":"ONE"') >= 0 and out.find('"b":"two!"') >= 0,
        "decomposed parallel run aggregate: " + out,
    )
    var plan = orch.decomposed()
    assert_true(
        String(Python.evaluate("lambda d: d['b']")(plan)) == "two",
        "decomposed() exposes the plan",
    )


def test_run_map_parallel_concurrency() raises:
    """Run_map executes sub-agents concurrently (not serially)."""
    var orch = MultiAgentOrchestrator()
    orch.register("x", _py_sleep_upper())
    orch.register("y", _py_sleep_upper())
    var t0 = _now_ms()
    var out = orch.run_map("go")
    var elapsed = _now_ms() - t0
    assert_true(
        out.find('"x":"GO"') >= 0 and out.find('"y":"GO"') >= 0,
        "both concurrent outputs present: " + out,
    )
    # Two 200ms sleeps in parallel take ~200ms, not ~400ms; 350ms budget.
    assert_true(elapsed < 350, "parallel elapsed ms: " + String(elapsed))


def test_text_concat_aggregator() raises:
    """Text_concat_aggregator joins 'name: output' lines."""
    var orch = MultiAgentOrchestrator(aggregator=text_concat_aggregator("\n"))
    orch.register("a", _py_upper())
    orch.register("b", _py_bang())
    var out = orch.run("hi")
    assert_true(
        out.find("a: HI") >= 0 and out.find("b: hi!") >= 0,
        "concat lines present: " + out,
    )
    assert_true(out.find("a: HI") < out.find("b: hi!"), "insertion order kept: " + out)


def test_custom_aggregator() raises:
    """A custom aggregator callable drives the final summary."""
    var orch = MultiAgentOrchestrator(
        aggregator=Python.evaluate("lambda r: '|'.join(r.values())")
    )
    orch.register("a", _py_upper())
    orch.register("b", _py_bang())
    var out = orch.run("hi")
    assert_true(out == "HI|hi!", "custom aggregate: " + out)


def test_parallel_error_propagates() raises:
    """A raising sub-agent aborts the orchestration with the error."""
    var orch = MultiAgentOrchestrator()
    orch.register("ok", _py_upper())
    orch.register("bad", _py_raise())
    var raised = False
    try:
        _ = orch.run("go")
    except e:
        raised = True
        assert_true(
            String(e).find("boom") >= 0,
            "error mentions the raised cause: " + String(e),
        )
    assert_true(raised, "parallel error should propagate")


def test_run_twice_recomputes() raises:
    """Re-running recomputes every sub-agent and refreshes results."""
    var orch = MultiAgentOrchestrator()
    orch.register("a", _py_upper())
    var first = orch.run("x")
    var second = orch.run("yy")
    assert_true(first == '{"a":"X"}', "first run: " + first)
    assert_true(second == '{"a":"YY"}', "second run: " + second)
    var res = orch.sub_results()
    assert_true(
        String(Python.evaluate("lambda d: d['a']")(res)) == "YY",
        "sub_results refreshed: " + String(Python.evaluate("lambda d: d['a']")(res)),
    )


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def main() raises:
    test_empty_no_subagents()
    print("  PASS test_empty_no_subagents")
    test_register_count_names()
    print("  PASS test_register_count_names")
    test_fan_out_default()
    print("  PASS test_fan_out_default")
    test_split_planner_decompose()
    print("  PASS test_split_planner_decompose")
    test_run_decomposed()
    print("  PASS test_run_decomposed")
    test_run_map_parallel_concurrency()
    print("  PASS test_run_map_parallel_concurrency")
    test_text_concat_aggregator()
    print("  PASS test_text_concat_aggregator")
    test_custom_aggregator()
    print("  PASS test_custom_aggregator")
    test_parallel_error_propagates()
    print("  PASS test_parallel_error_propagates")
    test_run_twice_recomputes()
    print("  PASS test_run_twice_recomputes")
    print("test_agent_multi: PASS (10 tests)")
