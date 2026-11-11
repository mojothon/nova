"""Regression net for the agent engine loop — ``agent.engine_loop``.

The module was only ever *executed indirectly* (``Agent.run`` drives it
through the mock servers in ``test_agent.mojo``), so its own contracts
were never asserted: prompt-token estimation, primary→backup failover
counting, error propagation without a backup, and the vendor-preset
fill of blank endpoint config.

Covered here, all offline against the OpenAI mock server:

* ``_estimate_prompt_tokens`` — positive and monotonically growing
  with message size;
* healthy primary — the reply comes back, ``fallback_count`` stays 0;
* dead primary + configured backup — the same request succeeds against
  the backup and ``fallback_count`` is exactly 1;
* dead primary, no backup — the primary error propagates unchanged
  (no retry, no wrap);
* vendor preset fill — ``Agent(llm_vendor="deepseek", model="gpt-4o")``
  sends ``deepseek-chat`` (the preset replaces the placeholder model);
  observed through the ``agent.llm`` trace span's ``model`` attribute,
  which ``_llm_chat`` sets from the *effective* model.

Not covered: ``_run_stream_loop`` — it needs a full ``Agent.run`` with
an MCP server attached, which is exactly what ``test_agent.mojo``
already drives end to end; and streaming delivery per se, which the
LLM facade tests cover.
"""

from std.python import Python, PythonObject

from nova.agent.agent import Agent
from nova.agent.engine_loop import _estimate_prompt_tokens, _llm_chat
from nova.llm.types import Message
from nova.observability.metrics import metrics_render, metrics_reset
from nova.observability.trace import trace_export_ndjson, trace_reset
from nova.testing.check import check


def _start_llm_server() raises -> String:
    var sub = Python.import_module("subprocess")
    var args = Python.list()
    args.append(PythonObject("python"))
    args.append(PythonObject("tests/openai_mock_server.py"))
    args.append(PythonObject("0"))
    args.append(PythonObject("direct"))
    var proc = sub.Popen(
        args,
        stdout=sub.PIPE,
        stderr=sub.DEVNULL,
        universal_newlines=PythonObject(True),
    )
    var line = proc.stdout.readline()
    var port = String(line).strip()
    _set_sys("_nova_engine_loop_proc", proc)
    return "http://127.0.0.1:" + port + "/v1"


def _set_sys(key: String, value: PythonObject) raises:
    var sys_mod = Python.import_module("sys")
    _ = Python.evaluate("lambda s, k, v: s.__setattr__(k, v)")(
        sys_mod, PythonObject(key), value
    )


def _get_sys(key: String) raises -> PythonObject:
    var sys_mod = Python.import_module("sys")
    return Python.evaluate("lambda s, k: s.__getattribute__(k)")(
        sys_mod, PythonObject(key)
    )


def _stop_server() raises:
    var proc = _get_sys("_nova_engine_loop_proc")
    _ = proc.terminate()
    _ = proc.wait()


def _msgs() raises -> List[Message]:
    var m = List[Message]()
    m.append(Message.user("What is 2+2?"))
    return m^


# ── token estimation ──────────────────────────────────────────────


def case_estimate_positive_and_monotonic() raises:
    var a = Agent(llm_url="http://127.0.0.1:9/v1")
    var small = _estimate_prompt_tokens(a, _msgs())
    check(small > 0, "estimate is positive, got " + String(small))

    var big = List[Message]()
    var filler = "x" * 2000
    big.append(Message.user(filler))
    var large = _estimate_prompt_tokens(a, big)
    check(large > small, "longer prompt estimates more tokens")


# ── healthy primary ───────────────────────────────────────────────


def case_primary_healthy_no_fallback() raises:
    var llm_url = _start_llm_server()
    trace_reset()
    metrics_reset()
    var a = Agent(llm_url=llm_url, model="mock-gpt", timeout_ms=8_000)
    var reply = _llm_chat(a, _msgs(), "")
    check(reply.content.byte_length() > 0, "reply has content")
    check(
        len(reply.tool_calls) == 0,
        "direct mode answers without tool calls",
    )
    check(a.fallback_count == 0, "healthy primary never falls back")
    check(
        reply.prompt_tokens > 0,
        "usage from the server flows through, got "
        + String(reply.prompt_tokens),
    )
    _stop_server()


# ── failover ──────────────────────────────────────────────────────


def case_failover_to_backup() raises:
    var llm_url = _start_llm_server()
    metrics_reset()
    trace_reset()
    # Port 9 (discard) is a guaranteed dead endpoint.
    var a = Agent(
        llm_url="http://127.0.0.1:9/v1",
        backup_llm_url=llm_url,
        model="mock-gpt",
        timeout_ms=3_000,
    )
    var reply = _llm_chat(a, _msgs(), "")
    check(reply.content.byte_length() > 0, "backup answered the request")
    check(a.fallback_count == 1, "one fallback counted, got "
        + String(a.fallback_count))
    var m = metrics_render()
    check(
        m.find("nova_agent_fallbacks_total 1") >= 0,
        "fallback metric recorded:\n" + m,
    )
    var ndjson = trace_export_ndjson()
    check(
        ndjson.find("agent.llm.fallback") >= 0,
        "the fallback span is recorded:\n" + ndjson,
    )
    check(
        ndjson.find('"status":"error"') >= 0,
        "the dead primary span ends in error:\n" + ndjson,
    )
    _stop_server()


def case_no_backup_propagates() raises:
    var raised = False
    var a = Agent(llm_url="http://127.0.0.1:9/v1", timeout_ms=3_000)
    try:
        var _ = _llm_chat(a, _msgs(), "")
    except e:
        raised = True
        check(String(e).byte_length() > 0, "the primary error carries text")
    check(raised, "dead primary without backup raises")


# ── vendor preset fill ────────────────────────────────────────────


def case_vendor_fills_placeholder_model() raises:
    var llm_url = _start_llm_server()
    trace_reset()
    # URL is given explicitly (mock), but the model is the OpenAI
    # placeholder: the deepseek preset must replace it with
    # "deepseek-chat" before the request is built.
    var a = Agent(
        llm_url=llm_url,
        llm_vendor="deepseek",
        model="gpt-4o",
        timeout_ms=8_000,
    )
    var reply = _llm_chat(a, _msgs(), "")
    check(reply.content.byte_length() > 0, "vendor agent got a reply")
    var ndjson = trace_export_ndjson()
    check(
        ndjson.find("agent.llm") >= 0,
        "llm span present:\n" + ndjson,
    )
    check(
        ndjson.find('"model":"deepseek-chat"') >= 0,
        "placeholder model replaced by the vendor preset:\n" + ndjson,
    )
    check(
        ndjson.find('"model":"gpt-4o"') < 0,
        "the placeholder never reaches the span attrs",
    )
    _stop_server()


def main() raises:
    print()
    print("=== agent engine loop regression net ===")
    print()

    case_estimate_positive_and_monotonic()
    case_primary_healthy_no_fallback()
    case_failover_to_backup()
    case_no_backup_propagates()
    case_vendor_fills_placeholder_model()

    print()
    print("all agent engine loop cases passed")
