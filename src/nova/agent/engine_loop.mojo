"""Agent engine — ReAct loop, LLM channel and token accounting.

Split out of ``agent.mojo`` (architecture debt #4: god-file cleanup).
Contains the main run loop body (``_run_stream_loop``), the LLM round
trip helper (``_llm_chat``) and prompt-token estimation.  Every
function takes the ``Agent`` as a ``mut`` (or read-only) reference so
the struct itself stays a thin data holder exposing only its public
API.

Imported by ``agent.mojo``; imports ``Agent`` back from it and the
tool-execution helpers from ``engine_tools.mojo`` (Mojo 1.0 tolerates
same-package circular imports).
"""

from std.collections import List, Optional
from std.python import PythonObject

from nova.llm.types import Message, ChatRequest, ChatResponse
from nova.llm.extra import (
    OpenAICompatProvider,
    estimate_request_tokens,
    estimate_tokens,
)
from nova.observability.trace import trace_span_start, trace_span_end
from nova.observability.metrics import (
    metrics_inc,
    metrics_observe,
)

from nova.agent.agent import Agent
from nova.agent.types import _LlmReply, AgentResult, AgentTurn
from nova.agent.vendor import _stream_reply, _vendor_defaults
from nova.agent.engine_tools import (
    _collect_tools_json,
    _decide_and_invoke,
    _invoke_parallel,
)
from nova.agent.metrics import _register_agent_metrics, _wall_clock_ms


def _estimate_prompt_tokens(agent: Agent, messages: List[Message]) raises -> Int:
    """Estimate prompt tokens when the server reports no ``usage``."""
    var req = ChatRequest(
        model=agent.model, messages=messages.copy(), stream=False
    )
    return estimate_request_tokens(req)


def _llm_chat(
    mut agent: Agent,
    messages: List[Message],
    tools_json: String,
    stream: Bool = False,
    on_delta: Optional[PythonObject] = None,
) raises -> _LlmReply:
    """Ask the LLM through the unified ``ChatProvider`` channel.

    The request is serialized by :class:`OpenAICompatProvider` (the
    ``ChatProvider`` contract shared with ``nova.llm`` — same
    ``build_payload`` mapping and ``ChatResponse`` parsing as the
    provider layer), so the agent and the LLM facade speak one wire
    format.  When :attr:`agent.llm_vendor` is set, blank endpoint
    configuration (URL, key, placeholder model) is filled from the
    vendor preset before the request is built.  The primary endpoint
    is tried first; if the call raises (network error, timeout, or a
    non-2xx status) and a backup endpoint is configured, the same
    request is retried once against the backup and
    :attr:`agent.fallback_count` is incremented.  Without a backup, the
    primary error propagates unchanged.

    With *stream* set, the request is a streaming one and each
    content delta is pushed to *on_delta* (``(delta: str) -> None``;
    ``None`` disables forwarding) — tool calls streamed as
    fragments are reassembled by the provider layer and surfaced in
    the returned reply.
    """
    # Resolve vendor presets first: a blank llm_url / api_key falls
    # back to the vendor's default endpoint and env var; the
    # placeholder model "gpt-4o" is replaced by the vendor's default.
    var eff_model = agent.model
    var eff_url = agent.llm_url
    var eff_key = agent.api_key
    var eff_env = ""
    var vendor = agent.llm_vendor
    if vendor != "":
        var vd = _vendor_defaults(vendor)
        if eff_url == "":
            eff_url = vd.base_url
        if eff_model == "gpt-4o":
            eff_model = vd.default_model
        eff_env = vd.env_var
    # Unwrap the optional delta callback: None means no forwarding
    # (the caller is run(), not a stream consumer).  PythonObject()
    # is Python's None, which _stream_reply skips — but it must be
    # built here at runtime: a PythonObject() *default argument*
    # forces the compiler to evaluate it at compile time, where the
    # Python interpreter global init it triggers cannot run.
    var cb = PythonObject()
    if on_delta:
        cb = on_delta.value().copy()
    var req = ChatRequest(
        model=eff_model,
        messages=messages.copy(),
        temperature=0.7,
        max_tokens=2048,
        stream=stream,
        tools=tools_json,
    )
    _register_agent_metrics()
    metrics_inc("nova_agent_llm_calls_total")
    var llm_t0 = _wall_clock_ms()
    var llm_span = trace_span_start(
        "agent.llm", {"model": eff_model, "stream": String(Int(stream))}
    )
    var primary = OpenAICompatProvider(
        api_key=eff_key,
        base_url=eff_url,
        default_model=eff_model,
        timeout_ms=agent.timeout_ms,
        max_retries=agent.max_retries,
        env_var=eff_env,
    )
    try:
        if stream:
            var reply = _stream_reply(primary, req.copy(), cb)
            metrics_observe(
                "nova_agent_llm_duration_seconds",
                Float64(_wall_clock_ms() - llm_t0) / 1000.0,
            )
            trace_span_end(llm_span, "ok")
            return reply^
        var reply2 = _LlmReply.from_chat_response(primary.chat(req.copy()))
        metrics_observe(
            "nova_agent_llm_duration_seconds",
            Float64(_wall_clock_ms() - llm_t0) / 1000.0,
        )
        trace_span_end(llm_span, "ok")
        return reply2^
    except e:
        metrics_observe(
            "nova_agent_llm_duration_seconds",
            Float64(_wall_clock_ms() - llm_t0) / 1000.0,
        )
        if agent.backup_llm_url == "":
            trace_span_end(llm_span, "error")
            raise e
        agent.fallback_count += 1
        metrics_inc("nova_agent_fallbacks_total")
        trace_span_end(llm_span, "error")
        var backup_url = agent.backup_llm_url
        var backup = OpenAICompatProvider(
            api_key=agent.backup_api_key,
            base_url=backup_url,
            default_model=eff_model,
            timeout_ms=agent.timeout_ms,
            max_retries=agent.max_retries,
            env_var=eff_env,
        )
        var backup_t0 = _wall_clock_ms()
        var backup_span = trace_span_start(
            "agent.llm.fallback", {"model": eff_model}
        )
        try:
            if stream:
                var reply3 = _stream_reply(backup, req, cb)
                metrics_observe(
                    "nova_agent_llm_duration_seconds",
                    Float64(_wall_clock_ms() - backup_t0) / 1000.0,
                )
                trace_span_end(backup_span, "ok")
                return reply3^
            var reply4 = _LlmReply.from_chat_response(backup.chat(req))
            metrics_observe(
                "nova_agent_llm_duration_seconds",
                Float64(_wall_clock_ms() - backup_t0) / 1000.0,
            )
            trace_span_end(backup_span, "ok")
            return reply4^
        except e2:
            metrics_observe(
                "nova_agent_llm_duration_seconds",
                Float64(_wall_clock_ms() - backup_t0) / 1000.0,
            )
            trace_span_end(backup_span, "error")
            raise e2


def _run_stream_loop(
    mut agent: Agent,
    user_message: String,
    on_delta: Optional[PythonObject] = None,
) raises -> AgentResult:
    """Run the agent, forwarding LLM text deltas to *on_delta*.

    Pass ``None`` (the default) to skip forwarding — this is
    exactly what :meth:`Agent.run` does internally, and the LLM
    requests then use the plain non-streaming path.

    Identical semantics to :meth:`Agent.run` (same ReAct loop, tool
    calls, ledger recording, cost accounting and audit trail), but
    every LLM round trip uses a streaming request: each content
    delta is pushed to *on_delta* (a Python callable
    ``(delta: str) -> None``) as it is produced.  Tool calls that
    stream (OpenAI sends ``tool_calls`` fragments across frames)
    are reassembled by the provider layer and drive the loop as in
    the non-streaming path.

    Raises:
        Error: If the LLM endpoint fails, an MCP tool fails, or the
            loop exceeds ``max_turns`` without a final answer.
    """
    var tools_json = _collect_tools_json(agent)
    var messages = List[Message]()
    messages.append(Message.system(agent.system_prompt))
    messages.append(Message.user(user_message))

    var trace = List[AgentTurn]()
    var tool_calls_count = 0
    var run_prompt_tokens = 0
    var run_completion_tokens = 0
    var run_cost = 0.0
    var run_fallbacks_start = agent.fallback_count
    var run_audit_start = len(agent.audit_log)

    # Stream only when a consumer wants deltas; without a callback
    # this is a plain non-streaming chat (run()'s path), keeping
    # the non-streaming server replies identical to pre-stream
    # behaviour.
    var stream_mode = False
    if on_delta:
        stream_mode = True
    var last_span = ""
    for turn in range(agent.max_turns):
        _register_agent_metrics()
        metrics_inc("nova_agent_turns_total")
        var turn_span = trace_span_start(
            "agent.turn", {"turn": String(turn), "model": agent.model}
        )
        last_span = turn_span
        var reply = _llm_chat(
            agent, messages, tools_json, stream_mode, on_delta
        )
        var p_tok = reply.prompt_tokens
        if p_tok < 0:
            p_tok = _estimate_prompt_tokens(agent, messages)
        var c_tok = reply.completion_tokens
        if c_tok < 0:
            var est_src = reply.content
            if est_src == "":
                est_src = reply.tool_calls_json
            c_tok = estimate_tokens(est_src)
        run_cost += agent.ledger.record(
            ChatResponse(
                content=reply.content,
                model=agent.model,
                finish_reason=reply.finish_reason,
                prompt_tokens=p_tok,
                completion_tokens=c_tok,
            ),
            agent.pricing,
        )
        run_prompt_tokens += p_tok
        run_completion_tokens += c_tok
        metrics_inc("nova_agent_tokens_total", p_tok + c_tok)
        if reply.finish_reason == "tool_calls" and len(reply.tool_calls) > 0:
            # Assistant message with the requested tool calls.
            messages.append(
                Message(
                    role="assistant",
                    content="",
                    tool_calls=reply.tool_calls_json,
                )
            )
            if agent.parallel_tools and len(reply.tool_calls) > 1:
                # Parallel path: an empty outcome list means the batch
                # was not parallelizable (peer/unknown tool) — fall
                # back to the sequential loop below.
                var outcomes = _invoke_parallel(
                    agent, reply.tool_calls, tool_calls_count, trace, turn
                )
                if len(outcomes) > 0:
                    for oi in range(len(outcomes)):
                        messages.append(
                            Message(
                                role="tool",
                                content=outcomes[oi].content,
                                tool_call_id=outcomes[oi].id,
                            )
                        )
                    trace_span_end(turn_span, "ok")
                    continue
            for i in range(len(reply.tool_calls)):
                var tc = reply.tool_calls[i].copy()
                var result = _decide_and_invoke(
                    agent, tc, tool_calls_count, trace, turn
                )
                # Tool result message ties back via tool_call_id.
                messages.append(
                    Message(role="tool", content=result, tool_call_id=tc.id)
                )
            trace_span_end(turn_span, "ok")
            continue

        var audit = List[AgentTurn]()
        for ai in range(run_audit_start, len(agent.audit_log)):
            audit.append(agent.audit_log[ai].copy())
        trace_span_end(turn_span, "ok")
        return AgentResult(
            content=reply.content,
            turns=turn + 1,
            tool_calls=tool_calls_count,
            trace=trace,
            prompt_tokens=run_prompt_tokens,
            completion_tokens=run_completion_tokens,
            cost=run_cost,
            fallbacks=agent.fallback_count - run_fallbacks_start,
            audit=audit,
        )

    if last_span != "":
        trace_span_end(last_span, "error")
    raise Error(
        "Agent exceeded max_turns ("
        + String(agent.max_turns)
        + ") without a final answer"
    )
