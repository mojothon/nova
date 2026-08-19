"""Agent orchestration engine — LLM tool-calling loop over MCP tools.

方向一 (Agent protocol stack) 第二阶段.  A Nova-hosted agent that:

- talks to any OpenAI-compatible ``chat/completions`` endpoint over Flare's
  native ``HttpClient`` (no ``openai`` SDK dependency, mirroring how
  ``McpClient`` avoids ``urllib``)
- discovers tools from one or more MCP servers via ``McpClient``
- runs the standard tool-calling loop: the LLM decides which tool to call,
  the agent executes it through the matching MCP server, the tool result is
  fed back as a ``role="tool"`` message, and the LLM answers — or calls
  again — until a final answer or ``max_turns``.

Quick start::

    from nova.agent import Agent
    from nova.mcp import McpClient

    var mcp = McpClient("http://127.0.0.1:8000/mcp")
    var agent = Agent(llm_url="http://127.0.0.1:9000/v1", api_key="sk-...")
    agent.add_mcp(mcp)
    var result = agent.run("What is 1 + 2?")
    print(result.content)          # final answer
    print(result.tool_calls)       # how many tools were invoked

The engine is transport-level: it POSTs a standard OpenAI ``chat/completions``
payload (``tools`` in the function-calling schema) and parses
``choices[0].message.tool_calls``.  Any server that speaks that wire format
works — OpenAI, vLLM, Ollama, LM Studio, local proxies, ...
"""

from std.collections import List, Dict, Optional
from std.memory import unsafe_memcpy
from std.python import Python, PythonObject
from json.value import Value
from json.prelude import loads, dumps

from nova.llm.types import Message, ChatRequest, ChatResponse, StreamChunk
from nova.llm.extra import (
    CostLedger,
    ModelPricing,
    OpenAICompatProvider,
    default_pricing,
    estimate_request_tokens,
    estimate_tokens,
)
from nova.mcp.client import McpClient
from nova.a2a.client import A2AClient


# Human-in-the-loop: when an approval resolver answers "wait", the engine
# pauses and raises ``Error(approval_prefix() + <tool-call JSON>)`` so the
# caller (e.g. the HTTP layer) can route the pending tool call to a human.


def approval_prefix() -> String:
    """Prefix marking a human-in-the-loop pause payload in ``Error`` text.

    The payload after the prefix is a JSON object ``{name, arguments,
    id}`` describing the tool call that paused the run.
    """
    return "NOVA_APPROVAL_REQUIRED:"


def _wall_clock_ms() raises -> Int:
    """Epoch milliseconds (wall clock) via Python's ``time`` module.

    Used for audit timestamps; the audit trail timestamps every tool call
    even when the agent is later rebuilt per-request.
    """
    var v = Python.evaluate("int(__import__('time').time() * 1000)")
    return Int(py=v)


def _monotonic_ms() raises -> Int:
    """Monotonic milliseconds for tool-call duration measurement.

    Unlike the wall clock, ``time.monotonic`` is immune to NTP/clock
    adjustments, so durations stay meaningful across a long agent run.
    """
    var v = Python.evaluate("int(__import__('time').monotonic() * 1000)")
    return Int(py=v)


# ══════════════════════════════════════════════════════════════════════════════
# Byte helpers
# ══════════════════════════════════════════════════════════════════════════════


def _str_to_bytes(s: String) raises -> List[UInt8]:
    """Convert a String to raw UTF-8 bytes."""
    var n = s.byte_length()
    var out = List[UInt8]()
    if n == 0:
        return out^
    out.resize(n, UInt8(0))
    var src = s.as_bytes()
    unsafe_memcpy(dest=out.unsafe_ptr(), src=src.unsafe_ptr(), count=n)
    return out^


def _object_has(obj: Value, key: String) raises -> Bool:
    """Return True if *obj* (a JSON object) contains *key*."""
    if not obj.is_object():
        return False
    var keys = obj.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


# ══════════════════════════════════════════════════════════════════════════════
# Value types
# ══════════════════════════════════════════════════════════════════════════════


struct ToolCall(Movable, Copyable):
    """A single tool call the LLM requested.

    Args:
        id: Tool call id (echoed back in the ``role="tool"`` message).
        name: Tool name (must match an MCP tool advertised by a client).
        arguments: JSON object string of tool arguments.
    """
    var id: String
    var name: String
    var arguments: String

    def __init__(
        out self,
        id: String = "",
        name: String = "",
        arguments: String = "{}",
    ):
        self.id = id
        self.name = name
        self.arguments = arguments


struct AgentTurn(Movable, Copyable):
    """Record of one (attempted) tool call during an agent run.

    Doubles as the audit entry: :attr:`Agent.audit_log` accumulates these
    across runs (same content as per-run ``trace`` plus the audit fields)
    so the agent's tool usage is fully auditable after the fact.

    Args:
        step: Which LLM turn requested the tool call (1-based).
        tool_name: Tool that was invoked.
        tool_args: JSON arguments passed to the tool.
        tool_result: Text result returned by the MCP tool.
        ts_ms: Epoch milliseconds when the call was attempted.
        duration_ms: Wall-monotonic milliseconds the invocation took
            (0 for calls that did not reach the tool, e.g. rejected or
            paused ones).
        ok: Whether the tool executed and returned without raising.
        decision: The approval gate's answer: ``"approve"``, ``"reject"``,
            or ``"wait"``.
    """
    var step: Int
    var tool_name: String
    var tool_args: String
    var tool_result: String
    var ts_ms: Int
    var duration_ms: Int
    var ok: Bool
    var decision: String

    def __init__(
        out self,
        step: Int = 0,
        tool_name: String = "",
        tool_args: String = "",
        tool_result: String = "",
        ts_ms: Int = 0,
        duration_ms: Int = 0,
        ok: Bool = False,
        decision: String = "",
    ):
        self.step = step
        self.tool_name = tool_name
        self.tool_args = tool_args
        self.tool_result = tool_result
        self.ts_ms = ts_ms
        self.duration_ms = duration_ms
        self.ok = ok
        self.decision = decision


struct PeerAgent(Movable, Copyable):
    """A registered peer agent this Agent can route subtasks to.

    Multi-agent collaboration: the LLM names a peer through the
    ``call_agent`` tool and the engine creates a task on the peer's A2A
    endpoint, polls it to a terminal state, and feeds the peer's
    artifact text back as the tool result.

    Args:
        name: The name the LLM uses in ``call_agent``'s ``peer`` arg.
        client: A2A client bound to the peer's endpoint.
        description: Human-readable capability hint (surfaced in the
            ``call_agent`` tool description).
    """
    var name: String
    var description: String
    var client: A2AClient

    def __init__(
        out self,
        name: String,
        client: A2AClient,
        description: String = "",
    ):
        self.name = name
        self.description = description
        self.client = client.copy()


struct AgentResult(Movable, Copyable):
    """Outcome of an agent run.

    Args:
        content: The assistant's final answer.
        turns: Number of LLM round trips performed.
        tool_calls: Number of tool invocations executed.
        trace: Ordered log of tool calls (name, args, result).
        prompt_tokens: Prompt tokens billed for this run (parsed from the
            response ``usage`` when reported, else estimated).
        completion_tokens: Completion tokens billed for this run.
        cost: USD cost of this run under the agent's pricing table.
        fallbacks: Number of times this run fell back from the primary LLM
            endpoint to the backup (0 when no backup is configured or the
            primary never failed).
        audit: Audit snapshot of this run's tool calls (same entries as
            ``trace`` plus timestamps, duration, success flag and the
            approval decision).  Empty when the run made no tool calls.
    """
    var content: String
    var turns: Int
    var tool_calls: Int
    var trace: List[AgentTurn]
    var prompt_tokens: Int
    var completion_tokens: Int
    var cost: Float64
    var fallbacks: Int
    var audit: List[AgentTurn]

    def __init__(
        out self,
        content: String = "",
        turns: Int = 0,
        tool_calls: Int = 0,
        trace: List[AgentTurn] = List[AgentTurn](),
        prompt_tokens: Int = 0,
        completion_tokens: Int = 0,
        cost: Float64 = 0.0,
        fallbacks: Int = 0,
        audit: List[AgentTurn] = List[AgentTurn](),
    ):
        self.content = content
        self.turns = turns
        self.tool_calls = tool_calls
        self.trace = trace.copy()
        self.prompt_tokens = prompt_tokens
        self.completion_tokens = completion_tokens
        self.cost = cost
        self.fallbacks = fallbacks
        self.audit = audit.copy()


struct _LlmReply(Movable, Copyable):
    """Parsed chat completion response (internal).

    ``prompt_tokens`` / ``completion_tokens`` are ``-1`` when the server
    reported no ``usage`` (the agent then estimates them offline).
    """
    var content: String
    var finish_reason: String
    var tool_calls: List[ToolCall]
    var tool_calls_json: String
    var prompt_tokens: Int
    var completion_tokens: Int

    def __init__(
        out self,
        content: String = "",
        finish_reason: String = "",
        tool_calls: List[ToolCall] = List[ToolCall](),
        tool_calls_json: String = "",
        prompt_tokens: Int = -1,
        completion_tokens: Int = -1,
    ):
        self.content = content
        self.finish_reason = finish_reason
        self.tool_calls = tool_calls.copy()
        self.tool_calls_json = tool_calls_json
        self.prompt_tokens = prompt_tokens
        self.completion_tokens = completion_tokens

    @staticmethod
    def from_chat_response(resp: ChatResponse) raises -> Self:
        """Convert a provider ``ChatResponse`` into the internal reply.

        Token counts of 0 (the provider default when the server reported
        no ``usage``) become -1 so the run loop falls back to an offline
        estimate — mirroring the wire-parser behaviour.
        """
        var ptok = -1 if resp.prompt_tokens == 0 else resp.prompt_tokens
        var ctok = -1 if resp.completion_tokens == 0 else resp.completion_tokens
        return Self(
            content=resp.content,
            finish_reason=resp.finish_reason,
            tool_calls=_tool_calls_from_json(resp.tool_calls),
            tool_calls_json=resp.tool_calls,
            prompt_tokens=ptok,
            completion_tokens=ctok,
        )

    @staticmethod
    def from_stream_chunks(
        chunks: List[StreamChunk], tool_calls_json: String = ""
    ) raises -> Self:
        """Assemble a reply from streamed deltas.

        Content is the concatenation of every chunk's delta; the finish
        reason is the last non-empty one.  *tool_calls_json* is the
        complete reassembled ``tool_calls`` array (produced by
        :func:`nova.llm.provider._parse_openai_sse` on the final chunk).
        Token counts are ``-1`` — OpenAI streams report no ``usage``
        unless explicitly requested, so the run loop falls back to the
        offline estimate.
        """
        var content = ""
        var finish = ""
        for i in range(len(chunks)):
            content += chunks[i].content
            if chunks[i].finish_reason != "":
                finish = chunks[i].finish_reason
        return Self(
            content=content,
            finish_reason=finish,
            tool_calls=_tool_calls_from_json(tool_calls_json),
            tool_calls_json=tool_calls_json,
            prompt_tokens=-1,
            completion_tokens=-1,
        )


# ══════════════════════════════════════════════════════════════════════════════
# Agent
# ══════════════════════════════════════════════════════════════════════════════


struct Agent(Movable):
    """ReAct-style agent: LLM + MCP tool clients.

    Args:
        llm_url: Base URL of an OpenAI-compatible endpoint, e.g.
            ``"http://127.0.0.1:9000/v1"``.  The engine appends
            ``/chat/completions``.
        api_key: Bearer token for the LLM endpoint (empty disables the
            Authorization header — fine for local servers).
        model: Model name sent in the payload.
        system_prompt: System instruction for the agent.
        max_turns: Cap on LLM round trips per run.
        timeout_ms: HTTP timeout for LLM calls.
        backup_llm_url: Optional second OpenAI-compatible endpoint.  When
            set, a failed primary LLM call (connection error, timeout, or
            non-2xx HTTP status) is retried once against the backup before
            the run raises.  Empty disables failover.
        backup_api_key: Bearer token for the backup endpoint (empty
            disables the Authorization header).
        llm_vendor: Preset vendor configuration — one of ``"deepseek"``,
            ``"qwen"``, ``"gemini"``, ``"mistral"`` or ``"ollama"``.
            When set, the vendor's default base URL and API-key env var
            fill any blank ``llm_url`` / ``api_key``, and the vendor's
            default model replaces the placeholder ``"gpt-4o"`` unless
            *model* was set explicitly.  Explicit values always win.
            Empty disables the preset (plain OpenAI-compatible endpoint).
        approval: Human-in-the-loop gate.  A callable
            ``(tool_name, tool_args, tool_call_id) -> str`` returning
            ``"approve"`` (invoke the tool), ``"reject"`` (report the
            rejection to the LLM without invoking), or ``"wait"`` (pause
            the run — see ``APPROVAL_PREFIX``).  Defaults to an
            auto-approve resolver (no gating).

    Cost accounting: every LLM round trip is recorded in :attr:`ledger`
    (token usage parsed from the response ``usage`` when reported, else
    estimated offline); each :attr:`AgentResult` carries the run's totals
    and USD cost.  Pricing defaults to :func:`nova.llm.default_pricing`
    and can be overridden with :meth:`set_pricing`.

    Failover: :attr:`fallback_count` counts lifetime primary→backup
    switches across runs; each :attr:`AgentResult` carries the run's
    :attr:`fallbacks` snapshot.
    """
    var llm_url: String
    var api_key: String
    var model: String
    var system_prompt: String
    var max_turns: Int
    var timeout_ms: Int
    var backup_llm_url: String
    var backup_api_key: String
    var llm_vendor: String
    var approval: PythonObject
    var clients: List[McpClient]
    var peers: List[PeerAgent]
    var ledger: CostLedger
    var pricing: List[ModelPricing]
    var fallback_count: Int
    var audit_log: List[AgentTurn]

    def __init__(
        out self,
        llm_url: String,
        api_key: String = "",
        model: String = "gpt-4o",
        system_prompt: String = (
            "You are a helpful assistant. Use the available tools to "
            "answer questions when they can help."
        ),
        max_turns: Int = 8,
        timeout_ms: Int = 30_000,
        backup_llm_url: String = "",
        backup_api_key: String = "",
        llm_vendor: String = "",
    ) raises:
        self.llm_url = llm_url
        self.api_key = api_key
        self.model = model
        self.system_prompt = system_prompt
        self.max_turns = max_turns
        self.timeout_ms = timeout_ms
        self.backup_llm_url = backup_llm_url
        self.backup_api_key = backup_api_key
        self.llm_vendor = llm_vendor
        self.approval = Python.evaluate("lambda name, args, cid: 'approve'")
        self.clients = List[McpClient]()
        self.peers = List[PeerAgent]()
        self.ledger = CostLedger()
        self.pricing = default_pricing()
        self.fallback_count = 0
        self.audit_log = List[AgentTurn]()

    # ── tool registry ───────────────────────────────────────────────────────

    def add_mcp(mut self, client: McpClient):
        """Register an MCP client; its tools become available to the LLM.

        The client is connected lazily on the first run that needs it.
        """
        self.clients.append(client.copy())

    def add_peer(mut self, name: String, client: A2AClient, description: String = ""):
        """Register a peer agent for multi-agent collaboration.

        The peer is exposed to the LLM as the ``call_agent`` tool: the
        model names the peer plus a subtask message, and the engine
        routes the message to the peer's A2A endpoint, waits for the
        task to finish, and feeds the result back.
        """
        self.peers.append(PeerAgent(name=name, client=client, description=description))

    def tool_count(mut self) raises -> Int:
        """Return the total number of tools across all registered clients."""
        var tools_json = self._collect_tools_json()
        var val = loads(tools_json)
        return val.array_count()

    # ── cost accounting ──────────────────────────────────────────────────────

    def set_pricing(mut self, pricing: List[ModelPricing]) raises:
        """Override the per-model USD pricing table used by the ledger.

        Defaults to :func:`nova.llm.default_pricing` (public list prices).
        Pass your own negotiated rates, e.g.::

            agent.set_pricing([
                ModelPricing(model="mock-gpt",
                             input_per_mtok=1.0,
                             output_per_mtok=2.0),
            ])
        """
        self.pricing = pricing.copy()

    def ledger_summary(self) raises -> String:
        """Human-readable lifetime token/cost summary across all runs."""
        return self.ledger.summary()

    # ── main loop ────────────────────────────────────────────────────────────

    def run(mut self, user_message: String) raises -> AgentResult:
        """Run the agent: answer *user_message*, calling tools as needed.

        Each LLM round trip is recorded in :attr:`ledger` (usage parsed
        from the response when the server reports it, else estimated);
        the returned :attr:`AgentResult` carries this run's token totals
        and USD cost.  Partial runs that raise still leave their recorded
        calls in :attr:`ledger`.

        This is the non-streaming entry point — it delegates to
        :meth:`run_stream` with no delta callback.

        Raises:
            Error: If the LLM endpoint fails, an MCP tool fails, or the
                loop exceeds ``max_turns`` without a final answer.
        """
        return self.run_stream(user_message)

    def run_stream(
        mut self,
        user_message: String,
        on_delta: Optional[PythonObject] = None,
    ) raises -> AgentResult:
        """Run the agent, forwarding LLM text deltas to *on_delta*.

        Pass ``None`` (the default) to skip forwarding — this is
        exactly what :meth:`run` does internally, and the LLM requests
        then use the plain non-streaming path.

        Identical semantics to :meth:`run` (same ReAct loop, tool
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
        var tools_json = self._collect_tools_json()
        var messages = List[Message]()
        messages.append(Message.system(self.system_prompt))
        messages.append(Message.user(user_message))

        var trace = List[AgentTurn]()
        var tool_calls_count = 0
        var run_prompt_tokens = 0
        var run_completion_tokens = 0
        var run_cost = 0.0
        var run_fallbacks_start = self.fallback_count
        var run_audit_start = len(self.audit_log)

        # Stream only when a consumer wants deltas; without a callback
        # this is a plain non-streaming chat (run()'s path), keeping
        # the non-streaming server replies identical to pre-stream
        # behaviour.
        var stream_mode = False
        if on_delta:
            stream_mode = True
        for turn in range(self.max_turns):
            var reply = self._llm_chat(
                messages, tools_json, stream_mode, on_delta
            )
            var p_tok = reply.prompt_tokens
            if p_tok < 0:
                p_tok = self._estimate_prompt_tokens(messages)
            var c_tok = reply.completion_tokens
            if c_tok < 0:
                var est_src = reply.content
                if est_src == "":
                    est_src = reply.tool_calls_json
                c_tok = estimate_tokens(est_src)
            run_cost += self.ledger.record(
                ChatResponse(
                    content=reply.content,
                    model=self.model,
                    finish_reason=reply.finish_reason,
                    prompt_tokens=p_tok,
                    completion_tokens=c_tok,
                ),
                self.pricing,
            )
            run_prompt_tokens += p_tok
            run_completion_tokens += c_tok
            if reply.finish_reason == "tool_calls" and len(reply.tool_calls) > 0:
                # Assistant message with the requested tool calls.
                messages.append(
                    Message(role="assistant", content="", tool_calls=reply.tool_calls_json)
                )
                for i in range(len(reply.tool_calls)):
                    var tc = reply.tool_calls[i].copy()
                    var result = self._decide_and_invoke(
                        tc, tool_calls_count, trace, turn
                    )
                    # Tool result message ties back via tool_call_id.
                    messages.append(
                        Message(role="tool", content=result, tool_call_id=tc.id)
                    )
                continue

            var audit = List[AgentTurn]()
            for ai in range(run_audit_start, len(self.audit_log)):
                audit.append(self.audit_log[ai].copy())
            return AgentResult(
                content=reply.content,
                turns=turn + 1,
                tool_calls=tool_calls_count,
                trace=trace,
                prompt_tokens=run_prompt_tokens,
                completion_tokens=run_completion_tokens,
                cost=run_cost,
                fallbacks=self.fallback_count - run_fallbacks_start,
                audit=audit,
            )

        raise Error(
            "Agent exceeded max_turns ("
            + String(self.max_turns)
            + ") without a final answer"
        )

    # ── internals ────────────────────────────────────────────────────────────

    def _estimate_prompt_tokens(self, messages: List[Message]) raises -> Int:
        """Estimate prompt tokens when the server reports no ``usage``."""
        var req = ChatRequest(model=self.model, messages=messages.copy(), stream=False)
        return estimate_request_tokens(req)

    def _decide_and_invoke(
        mut self,
        tc: ToolCall,
        mut tool_calls_count: Int,
        mut trace: List[AgentTurn],
        turn: Int,
    ) raises -> String:
        """Gate one tool call through ``self.approval`` and execute it.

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
        payload).  Every attempt is also appended to :attr:`audit_log`
        (with a wall-clock timestamp, duration and the approval decision)
        so tool usage stays auditable even when a later turn raises.
        """
        var decision = String(
            self.approval(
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
            self.audit_log.append(paused^)
            raise Error(approval_prefix() + pause_json)

        var result = '{"error":"tool call rejected by user"}'
        var ok = False
        if decision == "approve":
            try:
                result = self._invoke_tool(tc.name, tc.arguments)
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
                self.audit_log.append(failed^)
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
        self.audit_log.append(entry^)
        return result

    def _collect_tools_json(mut self) raises -> String:
        """Build the OpenAI ``tools`` array from every MCP client.

        Each tool becomes ``{"type":"function","function":{name, description,
        parameters}}`` where ``parameters`` is the MCP ``inputSchema``.
        """
        var arr = loads("[]")
        for ci in range(len(self.clients)):
            if not self.clients[ci].connected:
                self.clients[ci].connect()
            var tools = self.clients[ci].list_tools()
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
        if len(self.peers) > 0:
            var call_fn = loads("{}")
            call_fn.set("name", Value("call_agent"))
            var desc = (
                "Route a subtask to another agent for delegation. Peers: "
            )
            for pi in range(len(self.peers)):
                if pi > 0:
                    desc += "; "
                desc += self.peers[pi].name
                if self.peers[pi].description != "":
                    desc += " (" + self.peers[pi].description + ")"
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

    def _invoke_tool(mut self, name: String, arguments: String) raises -> String:
        """Route a tool call: ``call_agent`` to a peer, else MCP."""
        if name == "call_agent":
            return self._invoke_peer_call(arguments)
        for ci in range(len(self.clients)):
            if not self.clients[ci].connected:
                self.clients[ci].connect()
            var tools = self.clients[ci].list_tools()
            for ti in range(len(tools)):
                if tools[ti].name == name:
                    return self.clients[ci].call_tool(name, arguments)
        raise Error("No MCP client provides tool '" + name + "'")

    def _invoke_peer_call(mut self, arguments: String) raises -> String:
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
        return self._invoke_peer(peer_name, message)

    def _invoke_peer(mut self, name: String, message: String) raises -> String:
        """Create a task on peer *name* and wait for its artifact text.

        Polls the peer's task status (50 ms interval, up to ~3 s) until
        a terminal state: ``completed`` returns the joined artifact
        text; ``failed``/``cancelled``/``rejected`` raise; a timeout
        raises.
        """
        var time = Python.import_module("time")
        for i in range(len(self.peers)):
            if self.peers[i].name == name:
                var client = self.peers[i].client.copy()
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
                    time.sleep(0.05)
                raise Error(
                    "Peer agent '" + name + "' task " + task_id + " timed out"
                )
        raise Error("No peer agent named '" + name + "'")

    def _llm_chat(
        mut self,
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
        format.  When :attr:`llm_vendor` is set, blank endpoint
        configuration (URL, key, placeholder model) is filled from the
        vendor preset before the request is built.  The primary endpoint
        is tried first; if the call raises (network error, timeout, or a
        non-2xx status) and a backup endpoint is configured, the same
        request is retried once against the backup and
        :attr:`fallback_count` is incremented.  Without a backup, the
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
        var eff_model = self.model
        var eff_url = self.llm_url
        var eff_key = self.api_key
        var eff_env = ""
        var vendor = self.llm_vendor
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
        var primary = OpenAICompatProvider(
            api_key=eff_key,
            base_url=eff_url,
            default_model=eff_model,
            timeout_ms=self.timeout_ms,
            env_var=eff_env,
        )
        try:
            if stream:
                return _stream_reply(primary, req.copy(), cb)
            return _LlmReply.from_chat_response(primary.chat(req.copy()))
        except e:
            if self.backup_llm_url == "":
                raise e
            self.fallback_count += 1
            var backup_url = self.backup_llm_url
            var backup = OpenAICompatProvider(
                api_key=self.backup_api_key,
                base_url=backup_url,
                default_model=eff_model,
                timeout_ms=self.timeout_ms,
                env_var=eff_env,
            )
            if stream:
                return _stream_reply(backup, req, cb)
            return _LlmReply.from_chat_response(backup.chat(req))


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


struct _VendorDefaults(Movable, Copyable):
    """Preset endpoint configuration for one LLM vendor.

    Mirrors :mod:`nova.llm.extra`'s vendor factories so the agent can
    pick a provider with a single ``llm_vendor`` string.
    """
    var base_url: String
    var env_var: String
    var default_model: String

    def __init__(
        out self,
        base_url: String,
        env_var: String,
        default_model: String,
    ):
        self.base_url = base_url
        self.env_var = env_var
        self.default_model = default_model


def _vendor_defaults(vendor: String) raises -> _VendorDefaults:
    """Return the preset config for *vendor* (deepseek|qwen|gemini|mistral|ollama).

    Raises:
        Error: If *vendor* is not a known preset name.
    """
    if vendor == "deepseek":
        return _VendorDefaults(
            base_url="https://api.deepseek.com",
            env_var="DEEPSEEK_API_KEY",
            default_model="deepseek-chat",
        )
    if vendor == "qwen":
        return _VendorDefaults(
            base_url="https://dashscope.aliyuncs.com/compatible-mode/v1",
            env_var="DASHSCOPE_API_KEY",
            default_model="qwen-plus",
        )
    if vendor == "gemini":
        return _VendorDefaults(
            base_url="https://generativelanguage.googleapis.com/v1beta/openai",
            env_var="GEMINI_API_KEY",
            default_model="gemini-2.0-flash",
        )
    if vendor == "mistral":
        return _VendorDefaults(
            base_url="https://api.mistral.ai/v1",
            env_var="MISTRAL_API_KEY",
            default_model="mistral-large-latest",
        )
    if vendor == "ollama":
        return _VendorDefaults(
            base_url="http://localhost:11434/v1",
            env_var="",
            default_model="llama3.1",
        )
    raise Error(
        "Unknown llm_vendor '" + vendor
        + "' (expected deepseek|qwen|gemini|mistral|ollama)"
    )


def _stream_reply(
    provider: OpenAICompatProvider,
    request: ChatRequest,
    on_delta: PythonObject,
) raises -> _LlmReply:
    """Stream *request* through *provider*, emitting deltas to *on_delta*.

    Collects the streamed chunks from the provider, forwards every
    content delta to *on_delta* (``(delta: str) -> None``; skipped when
    it is Python ``None``), and assembles the reply — including the
    reassembled ``tool_calls`` array the provider attached to the final
    chunk.  Used by :meth:`Agent._llm_chat` for both primary and backup
    endpoints.
    """
    var chunks = provider.chat_stream(request)
    var tjs = ""
    for i in range(len(chunks)):
        if chunks[i].content != "" and not Python.evaluate(
            "lambda o: int(o is None)"
        )(on_delta):
            var discard = on_delta(PythonObject(chunks[i].content))
            _ = discard  # suppress unused-result warning
        if chunks[i].tool_calls_json != "":
            tjs = chunks[i].tool_calls_json
    return _LlmReply.from_stream_chunks(chunks^, tjs)


def _tool_calls_from_json(tc_json: String) raises -> List[ToolCall]:
    """Parse an OpenAI ``message.tool_calls`` JSON array into ToolCalls.

    Each element is ``{id, type, function: {name, arguments}}``; the
    arguments string is passed through verbatim (it is the JSON the LLM
    generated for the tool).  Empty input yields an empty list.
    """
    var calls = List[ToolCall]()
    if tc_json == "":
        return calls^
    var val = loads(tc_json)
    if not val.is_array():
        return calls^
    var items = val.array_items()
    for i in range(len(items)):
        var tc = items[i].copy()
        var tcid = ""
        try:
            tcid = tc["id"].string_value()
        except:
            pass
        var fname = ""
        var fargs = ""
        if _object_has(tc, "function"):
            var fn_obj = tc["function"]
            fname = fn_obj["name"].string_value()
            try:
                fargs = fn_obj["arguments"].string_value()
            except:
                pass
        calls.append(ToolCall(id=tcid, name=fname, arguments=fargs))
    return calls^
