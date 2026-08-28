# ── Agent — value types (internal) ───────────────────────────────────
# Pure data types of the orchestration engine: tool calls, turns,
# peer agents, run results and the internal LLM reply wrapper.
# Split out of ``agent.mojo`` (architecture debt #4: god-file cleanup).
# ``agent.mojo`` (the ``Agent`` engine) is the sole consumer; this
# module never imports back into it.

from std.collections import List

from json.value import Value
from json.prelude import loads

from nova.llm.types import ChatResponse, StreamChunk
from nova.a2a.client import A2AClient


def _object_has(obj: Value, key: String) raises -> Bool:
    """Return True if *obj* (a JSON object) contains *key*."""
    if not obj.is_object():
        return False
    var keys = obj.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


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


struct _ParallelOutcome(Movable, Copyable):
    """One tool result produced by the parallel executor (internal).

    Args:
        id: Tool call id (echoed back in the ``role="tool"`` message).
        content: Tool result text (or the rejection payload).
    """
    var id: String
    var content: String

    def __init__(
        out self,
        id: String = "",
        content: String = "",
    ):
        self.id = id
        self.content = content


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
