"""Agent engine — tool execution (policy gates, routing, parallel dispatch).

Split out of ``agent.mojo`` (architecture debt #4: god-file cleanup).
Every function takes the ``Agent`` as a ``mut`` reference so the struct
itself stays a thin data holder exposing only its public API.

Imported by ``agent.mojo`` and ``engine_loop.mojo``; imports ``Agent``
back from ``agent.mojo`` (Mojo 1.0 tolerates same-package circular
imports).
"""

from std.collections import List
from std.python import Python, PythonObject
from json.value import Value
from json.prelude import loads, dumps

from nova.mcp.types import JsonSchema
from nova.observability.trace import trace_span_start, trace_span_end

from flare.runtime._libc_time import libc_nanosleep_ms
from nova.observability.metrics import (
    metrics_inc,
    metrics_observe,
)

from nova.agent.agent import Agent
from nova.agent.types import (
    _object_has,
    _ParallelOutcome,
    AgentTurn,
    ToolCall,
)
from nova.agent.vendor import _validate_tool_output
from nova.agent.parallel import _parallel_call_tools
from nova.agent.metrics import (
    approval_prefix,
    _wall_clock_ms,
    _monotonic_ms,
    _register_agent_metrics,
)
from nova.agent.toolkit import (
    builtin_specs,
    is_builtin,
    builtin_permission,
    permission_level,
    invoke_builtin,
)


# ── policy hooks ─────────────────────────────────────────────────────────────


def _run_pre_hooks(mut agent: Agent, name: String, arguments: String) raises -> String:
    """Run pre-call hooks; the first refusal string wins."""
    for h in agent.tool_pre_hooks:
        var refusal = String(h(PythonObject(name), PythonObject(arguments)))
        if refusal != "":
            return refusal
    return ""


def _run_post_hooks(
    mut agent: Agent, name: String, arguments: String, result: String
) raises -> String:
    """Run post-call hooks; each may rewrite the result."""
    var out = result
    for h in agent.tool_post_hooks:
        out = String(h(PythonObject(name), PythonObject(arguments), PythonObject(out)))
    return out


# ── tool routing ─────────────────────────────────────────────────────────────


def _invoke_tool(mut agent: Agent, name: String, arguments: String) raises -> String:
    """Route a tool call: built-in → ``call_agent`` peer → MCP.

    Policy gates run first: a blacklisted name, a permission ceiling
    below the tool's requirement, or a pre-hook refusal all feed a
    ``[policy]`` error back to the LLM (recorded in the audit log)
    instead of executing the tool.  Post-hooks may rewrite the result.

    MCP results are validated against the matching tool's declared
    ``outputSchema`` (see :func:`_validate_tool_output`) before being
    fed back to the LLM; a mismatch feeds back a schema-error payload
    instead of raw text so the LLM can self-correct.
    """
    _register_agent_metrics()
    metrics_inc("nova_agent_tool_calls_total")
    var tool_t0 = _wall_clock_ms()
    var tool_span = trace_span_start("agent.tool", {"tool": name})
    var denied = False
    for d in agent.denied_tools:
        if d == name:
            denied = True
            break
    var refusal = _run_pre_hooks(agent, name, arguments)
    if denied:
        refusal = "tool '" + name + "' is blacklisted"
    if is_builtin(name):
        var need_lvl = permission_level(builtin_permission(name))
        var have_lvl = permission_level(agent.tool_permission)
        if need_lvl > have_lvl:
            refusal = (
                "tool '" + name + "' requires permission level "
                + String(need_lvl) + " (agent ceiling " + String(have_lvl) + ")"
            )
    if refusal != "":
        agent.audit_log.append(
            AgentTurn(
                step=0,
                tool_name=name,
                tool_args=arguments,
                tool_result=refusal,
                ts_ms=_wall_clock_ms(),
                duration_ms=0,
                ok=False,
                decision="rejected",
            )
        )
        metrics_observe(
            "nova_agent_tool_duration_seconds",
            Float64(_wall_clock_ms() - tool_t0) / 1000.0,
        )
        trace_span_end(tool_span, "error")
        return "[policy] " + refusal
    var out = _invoke_tool_inner(agent, name, arguments)
    out = _run_post_hooks(agent, name, arguments, out)
    metrics_observe(
        "nova_agent_tool_duration_seconds",
        Float64(_wall_clock_ms() - tool_t0) / 1000.0,
    )
    trace_span_end(tool_span, "ok")
    return out


def _invoke_tool_inner(mut agent: Agent, name: String, arguments: String) raises -> String:
    """Execute *name* with *arguments* (policy gates already passed)."""
    # Built-in tools (permission ceiling is enforced by the policy gate
    # in _invoke_tool; here only execution happens).
    if is_builtin(name):
        return invoke_builtin(name, arguments, agent.tool_root)
    if name == "call_agent":
        return _invoke_peer_call(agent, arguments)
    for ci in range(len(agent.clients)):
        if not agent.clients[ci].connected:
            agent.clients[ci].connect()
        var tools = agent.clients[ci].list_tools()
        for ti in range(len(tools)):
            if tools[ti].name == name:
                var text = agent.clients[ci].call_tool(name, arguments)
                return _validate_tool_output(
                    text, tools[ti].output_schema.copy()
                )
    raise Error("No MCP client provides tool '" + name + "'")


def _invoke_peer_call(mut agent: Agent, arguments: String) raises -> String:
    """Parse a ``call_agent`` tool call and route it to the peer."""
    var val = loads(arguments)
    var peer_name = ""
    var message = ""
    if val.is_object():
        if _object_has(val, "peer"):
            peer_name = val["peer"].string_value()
        if _object_has(val, "message"):
            message = val["message"].string_value()
    if peer_name == "":
        raise Error("call_agent requires a 'peer' argument")
    if message == "":
        raise Error("call_agent requires a 'message' argument")
    return _invoke_peer(agent, peer_name, message)


def _invoke_peer(mut agent: Agent, name: String, message: String) raises -> String:
    """Create a task on peer *name* and wait for its artifact text.

    Polls the peer's task status (50 ms interval, up to ~3 s) until
    a terminal state: ``completed`` returns the joined artifact
    text; ``failed``/``cancelled``/``rejected`` raise; a timeout
    raises.
    """
    for i in range(len(agent.peers)):
        if agent.peers[i].name == name:
            var client = agent.peers[i].client.copy()
            var task_id = client.create_task(message)
            var max_waits = 60
            for _ in range(max_waits):
                var status = client.get_task_status(task_id)
                if status == "completed":
                    return client.extract_artifact_text(client.get_task(task_id))
                if (
                    status == "failed"
                    or status == "cancelled"
                    or status == "rejected"
                ):
                    raise Error(
                        "Peer agent '" + name + "' task " + task_id
                        + " ended as " + status
                    )
                _ = libc_nanosleep_ms(50)
            raise Error(
                "Peer agent '" + name + "' task " + task_id + " timed out"
            )
    raise Error("No peer agent named '" + name + "'")


# ── tools JSON + approval-gated dispatch ─────────────────────────────────────


def _collect_tools_json(mut agent: Agent) raises -> String:
    """Build the OpenAI ``tools`` array from built-ins + MCP clients.

    Each tool becomes ``{"type":"function","function":{name, description,
    parameters}}`` where ``parameters`` is the MCP ``inputSchema`` (or
    the built-in's JSON-Schema string).
    """
    var arr = loads("[]")
    # Built-in tools first (only those allowed by the permission ceiling;
    # a tool above the ceiling is omitted so the LLM never proposes it).
    if agent.builtin_enabled:
        for spec in builtin_specs():
            if permission_level(spec.permission) > permission_level(
                agent.tool_permission
            ):
                continue
            var fn_obj = loads("{}")
            fn_obj.set("name", Value(spec.name))
            fn_obj.set("description", Value(spec.description))
            var params = loads(spec.parameters_schema)
            fn_obj.set("parameters", params)
            var entry = loads("{}")
            entry.set("type", Value("function"))
            entry.set("function", fn_obj)
            arr.append(entry)
    for ci in range(len(agent.clients)):
        if not agent.clients[ci].connected:
            agent.clients[ci].connect()
        var tools = agent.clients[ci].list_tools()
        for ti in range(len(tools)):
            var t = tools[ti].copy()
            var fn_obj = loads("{}")
            fn_obj.set("name", Value(t.name))
            if t.description != "":
                fn_obj.set("description", Value(t.description))
            var params = t.input_schema.to_value()
            fn_obj.set("parameters", params)
            var entry = loads("{}")
            entry.set("type", Value("function"))
            entry.set("function", fn_obj)
            arr.append(entry)

    # Multi-agent: a single ``call_agent`` tool routes a subtask to a
    # named peer agent (each peer's capabilities ride in the
    # description).
    if len(agent.peers) > 0:
        var call_fn = loads("{}")
        call_fn.set("name", Value("call_agent"))
        var desc = (
            "Route a subtask to another agent for delegation. Peers: "
        )
        for pi in range(len(agent.peers)):
            if pi > 0:
                desc += "; "
            desc += agent.peers[pi].name
            if agent.peers[pi].description != "":
                desc += " (" + agent.peers[pi].description + ")"
        call_fn.set("description", Value(desc))
        var params = loads("{}")
        params.set("type", Value("object"))
        var props = loads("{}")
        var peer_prop = loads("{}")
        peer_prop.set("type", Value("string"))
        peer_prop.set(
            "description", Value("Name of the peer agent to route to")
        )
        props.set("peer", peer_prop)
        var msg_prop = loads("{}")
        msg_prop.set("type", Value("string"))
        msg_prop.set("description", Value("The subtask message for the peer agent"))
        props.set("message", msg_prop)
        params.set("properties", props)
        var reqs = loads("[]")
        reqs.append(Value("peer"))
        reqs.append(Value("message"))
        params.set("required", reqs)
        call_fn.set("parameters", params)
        var entry = loads("{}")
        entry.set("type", Value("function"))
        entry.set("function", call_fn)
        arr.append(entry)
    return dumps(arr)


def _decide_and_invoke(
    mut agent: Agent,
    tc: ToolCall,
    mut tool_calls_count: Int,
    mut trace: List[AgentTurn],
    turn: Int,
) raises -> String:
    """Gate one tool call through ``agent.approval`` and execute it.

    Returns the tool result text fed back to the LLM.  Decision
    semantics:

    - ``"approve"`` (default): invoke the tool via the MCP client.
    - ``"reject"``: do NOT invoke; return a rejection payload so the
      LLM sees the call was refused and can adapt its plan.
    - ``"wait"``: pause the run — raise ``Error(APPROVAL_PREFIX +
      <tool call JSON>)`` for the caller (e.g. an HTTP layer) to
      route to a human approver.

    ``tool_calls_count`` counts only actual invocations; ``trace``
    logs every attempted call (rejected ones carry the rejection
    payload).  Every attempt is also appended to ``agent.audit_log``
    (with a wall-clock timestamp, duration and the approval decision)
    so tool usage stays auditable even when a later turn raises.
    """
    var decision: String
    if agent.approval_gate.gated:
        decision = agent.approval_gate.decide(tc.name)
    else:
        decision = String(
            agent.approval(
                PythonObject(tc.name),
                PythonObject(tc.arguments),
                PythonObject(tc.id),
            )
        )
    var ts = _wall_clock_ms()
    var start = _monotonic_ms()
    if decision == "wait":
        var pause = loads("{}")
        pause.set("name", Value(tc.name))
        pause.set("arguments", Value(tc.arguments))
        pause.set("id", Value(tc.id))
        var pause_json = dumps(pause)
        var paused = AgentTurn(
            step=turn + 1,
            tool_name=tc.name,
            tool_args=tc.arguments,
            tool_result=pause_json,
            ts_ms=ts,
            duration_ms=0,
            ok=False,
            decision="wait",
        )
        trace.append(paused.copy())
        agent.audit_log.append(paused^)
        raise Error(approval_prefix() + pause_json)

    var result = '{"error":"tool call rejected by user"}'
    var ok = False
    if decision == "approve":
        try:
            result = _invoke_tool(agent, tc.name, tc.arguments)
            tool_calls_count += 1
            ok = True
        except e:
            var fail_ms = _monotonic_ms() - start
            var failed = AgentTurn(
                step=turn + 1,
                tool_name=tc.name,
                tool_args=tc.arguments,
                tool_result='{"error":"tool call failed: ' + String(e) + '"}',
                ts_ms=ts,
                duration_ms=fail_ms,
                ok=False,
                decision="approve",
            )
            trace.append(failed.copy())
            agent.audit_log.append(failed^)
            raise e
    var dur_ms = _monotonic_ms() - start
    var entry = AgentTurn(
        step=turn + 1,
        tool_name=tc.name,
        tool_args=tc.arguments,
        tool_result=result,
        ts_ms=ts,
        duration_ms=dur_ms,
        ok=ok,
        decision=decision,
    )
    trace.append(entry.copy())
    agent.audit_log.append(entry^)
    return result


def _invoke_parallel(
    mut agent: Agent,
    calls: List[ToolCall],
    mut tool_calls_count: Int,
    mut trace: List[AgentTurn],
    turn: Int,
) raises -> List[_ParallelOutcome]:
    """Execute a batch of MCP tool calls concurrently.

    Only MCP tools are parallelized.  When any call in the batch is a
    ``call_agent`` peer delegation or a name no MCP client exposes,
    the batch is handed back as an empty list so the caller falls
    back to the sequential path — those cases keep their sequential
    semantics (peer polling, unknown-tool errors) unchanged.

    Approval gating and audit/trace bookkeeping mirror
    :func:`_decide_and_invoke`: ``reject`` yields the rejection
    payload without invoking, ``wait`` raises the HITL pause error,
    and a tool failure aborts the run with the first error.  Every
    attempt is appended to ``agent.audit_log`` exactly like the
    sequential path.

    The concurrent HTTP work runs in Python threads (Python's
    ``http.client`` releases the GIL during socket I/O) — the only
    real concurrency Mojo 1.0 exposes, and the same
    ``ThreadPoolExecutor`` pattern the multi-agent orchestrator
    already uses.
    """
    # 1) Resolve every call to an MCP endpoint before touching any
    #    bookkeeping: any miss (peer delegation or unknown tool)
    #    falls back to the sequential path with zero side effects.
    var ids = List[String]()
    var names = List[String]()
    var args = List[String]()
    var eps = List[PythonObject]()  # {"base", "sid", "timeout_ms", "bearer"}
    var schemas = List[JsonSchema]()  # output schemas, aligned with ids
    for i in range(len(calls)):
        var c = calls[i].copy()
        if c.name == "call_agent":
            return List[_ParallelOutcome]()
        var found = False
        for ci in range(len(agent.clients)):
            if not agent.clients[ci].connected:
                agent.clients[ci].connect()
            var tools = agent.clients[ci].list_tools()
            for ti in range(len(tools)):
                if tools[ti].name == c.name:
                    ids.append(c.id)
                    names.append(c.name)
                    args.append(c.arguments)
                    var ep_cfg = Python.dict()
                    _ = ep_cfg.__setitem__(
                        "base", value=PythonObject(agent.clients[ci].base_url)
                    )
                    _ = ep_cfg.__setitem__(
                        "sid", value=PythonObject(agent.clients[ci].session_id)
                    )
                    _ = ep_cfg.__setitem__(
                        "timeout_ms",
                        value=PythonObject(agent.clients[ci].timeout_ms),
                    )
                    _ = ep_cfg.__setitem__(
                        "bearer", value=PythonObject(agent.clients[ci].bearer_token)
                    )
                    eps.append(ep_cfg^)
                    schemas.append(tools[ti].output_schema.copy())
                    found = True
                    break
            if found:
                break
        if not found:
            # Sequential path raises the proper "no client provides
            # this tool" error; keep that behavior.
            return List[_ParallelOutcome]()

    # 2) Approval gate, sequentially (cheap, mirrors _decide_and_invoke).
    var decisions = List[String]()
    for i in range(len(ids)):
        decisions.append(
            (
                agent.approval_gate.decide(names[i])
                if agent.approval_gate.gated
                else String(
                    agent.approval(
                        PythonObject(names[i]),
                        PythonObject(args[i]),
                        PythonObject(ids[i]),
                    )
                )
            )
        )

    var ts = _wall_clock_ms()
    var approved = List[Int]()
    for i in range(len(decisions)):
        if decisions[i] == "wait":
            var pause = loads("{}")
            pause.set("name", Value(names[i]))
            pause.set("arguments", Value(args[i]))
            pause.set("id", Value(ids[i]))
            var pause_json = dumps(pause)
            var paused = AgentTurn(
                step=turn + 1,
                tool_name=names[i],
                tool_args=args[i],
                tool_result=pause_json,
                ts_ms=ts,
                duration_ms=0,
                ok=False,
                decision="wait",
            )
            trace.append(paused.copy())
            agent.audit_log.append(paused^)
            raise Error(approval_prefix() + pause_json)
        if decisions[i] == "approve":
            approved.append(i)

    # 3) Dispatch approved calls concurrently via Python threads.
    var py_reqs = Python.list()
    for ai in range(len(approved)):
        var i = approved[ai]
        var item = Python.list()
        _ = item.append(PythonObject(ids[i]))
        _ = item.append(PythonObject(names[i]))
        _ = item.append(PythonObject(args[i]))
        _ = item.append(eps[i])
        _ = py_reqs.append(item)
    var py_results = _parallel_call_tools(py_reqs, "2024-11-05")
    # py_results[i] = [id, ok, text, duration_ms] aligned with `approved`.

    # 4) Bookkeeping + outcome assembly (mirrors _decide_and_invoke).
    var outcomes = List[_ParallelOutcome]()
    for i in range(len(ids)):
        if decisions[i] == "reject":
            var rej = '{"error":"tool call rejected by user"}'
            var rejected = AgentTurn(
                step=turn + 1,
                tool_name=names[i],
                tool_args=args[i],
                tool_result=rej,
                ts_ms=ts,
                duration_ms=0,
                ok=False,
                decision="reject",
            )
            trace.append(rejected.copy())
            agent.audit_log.append(rejected^)
            outcomes.append(_ParallelOutcome(id=ids[i], content=rej))
            continue
        var pos = -1
        for ai in range(len(approved)):
            if approved[ai] == i:
                pos = ai
        var res = py_results.__getitem__(PythonObject(pos))
        var ok = Int(py=Python.int(res.__getitem__(PythonObject(1)))) != 0
        var text = String(res.__getitem__(PythonObject(2)))
        var dur = Int(py=Python.int(res.__getitem__(PythonObject(3))))
        if not ok:
            var failed = AgentTurn(
                step=turn + 1,
                tool_name=names[i],
                tool_args=args[i],
                tool_result='{"error":"tool call failed: ' + text + '"}',
                ts_ms=ts,
                duration_ms=dur,
                ok=False,
                decision="approve",
            )
            trace.append(failed.copy())
            agent.audit_log.append(failed^)
            raise Error("tool call failed: " + text)
        tool_calls_count += 1
        _register_agent_metrics()
        metrics_inc("nova_agent_tool_calls_total")
        metrics_observe(
            "nova_agent_tool_duration_seconds", Float64(dur) / 1000.0
        )
        var content = _validate_tool_output(text, schemas[i].copy())
        var entry = AgentTurn(
            step=turn + 1,
            tool_name=names[i],
            tool_args=args[i],
            tool_result=content,
            ts_ms=ts,
            duration_ms=dur,
            ok=True,
            decision="approve",
        )
        trace.append(entry.copy())
        agent.audit_log.append(entry^)
        outcomes.append(_ParallelOutcome(id=ids[i], content=content))
    return outcomes^
