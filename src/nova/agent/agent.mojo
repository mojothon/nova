"""Agent orchestration engine — LLM tool-calling loop over MCP tools.

A Nova-hosted agent that:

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

from std.collections import List, Optional
from std.python import Python, PythonObject
from json.prelude import loads

from nova.llm.extra import (
    CostLedger,
    ModelPricing,
    default_pricing,
)
from nova.mcp.client import McpClient
from nova.a2a.client import A2AClient
from nova.agent.state_cell import ApprovalGate, agent_state_global
from nova.agent.toolkit import ToolPermission

# Architecture debt #4 cleanup: the engine internals moved out of this
# god file into dedicated sibling modules — value types and the LLM-vendor
# helpers into ``types`` / ``vendor``, the parallel tool executor into
# ``parallel``, the module-level helpers into ``metrics``, tool execution
# into ``engine_tools`` and the ReAct loop / LLM channel into
# ``engine_loop``.  Symbols re-exported here keep downstream imports
# (``from nova.agent.agent import ...``) untouched.
from nova.agent.types import (
    AgentResult,
    AgentTurn,
    PeerAgent,
    ToolCall,
)
from nova.agent.vendor import (
    _vendor_defaults,
)
from nova.agent.parallel import (
    _str_to_bytes,
)
from nova.agent.metrics import (
    approval_prefix,
)
from nova.agent.engine_tools import (
    _collect_tools_json,
)
from nova.agent.engine_loop import (
    _run_stream_loop,
)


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
        parallel_tools: When True, a single LLM reply that requests more
            than one MCP tool call executes them concurrently (Python
            threads; Python's ``http.client`` releases the GIL during
            socket I/O) so a tool round costs the slowest call instead
            of the sum.  Batches that mix in a ``call_agent`` peer
            delegation or an unresolvable tool name fall back to
            sequential execution automatically.  Default False (pure-
            Mojo sequential execution).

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
    var max_retries: Int
    """Extra LLM attempts on 429/5xx (``0`` = no retries, the default).

    Threaded into the provider's :class:`RetryPolicy`: a chat call that
    returned an error produced no tokens, so re-sending it is recovery
    rather than a duplicate.
    """
    var backup_llm_url: String
    var backup_api_key: String
    var llm_vendor: String
    var approval: PythonObject
    """Tool-call gate: ``(name, args, call_id) -> 'approve' | 'wait'``.

    Auto-approves by default.  Kept a ``PythonObject`` — it is part of
    the frozen ``nova.Agent`` surface and callers replace it with their
    own callable.  HITL installs :attr:`approval_gate` instead, which is
    the Mojo path the engine takes when armed.
    """

    var approval_gate: ApprovalGate
    """Mojo gate used when HITL is armed (``_install_approval``)."""
    var clients: List[McpClient]
    var peers: List[PeerAgent]
    var ledger: CostLedger
    var pricing: List[ModelPricing]
    var fallback_count: Int
    var audit_log: List[AgentTurn]
    var parallel_tools: Bool
    var builtin_enabled: Bool
    var tool_root: String
    var tool_permission: ToolPermission
    var denied_tools: List[String]
    var tool_pre_hooks: List[PythonObject]
    var tool_post_hooks: List[PythonObject]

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
        max_retries: Int = 0,
        backup_llm_url: String = "",
        backup_api_key: String = "",
        llm_vendor: String = "",
        parallel_tools: Bool = False,
    ) raises:
        self.llm_url = llm_url
        self.api_key = api_key
        self.model = model
        self.system_prompt = system_prompt
        self.max_turns = max_turns
        self.timeout_ms = timeout_ms
        self.max_retries = max_retries
        self.backup_llm_url = backup_llm_url
        self.backup_api_key = backup_api_key
        self.llm_vendor = llm_vendor
        # ''approve''.format(...) is always 'approve': a constant callable
        # that swallows its three arguments without compiling source.
        self.approval = Python.import_module("functools").partial(
            Python.import_module("builtins").str.format, PythonObject("approve")
        )
        self.approval_gate = ApprovalGate(agent_state_global(), False)
        self.clients = List[McpClient]()
        self.peers = List[PeerAgent]()
        self.ledger = CostLedger()
        self.pricing = default_pricing()
        self.fallback_count = 0
        self.audit_log = List[AgentTurn]()
        self.parallel_tools = parallel_tools
        self.builtin_enabled = False
        self.tool_root = ""
        self.tool_permission = ToolPermission.read_only()
        self.denied_tools = List[String]()
        self.tool_pre_hooks = List[PythonObject]()
        self.tool_post_hooks = List[PythonObject]()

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
        var tools_json = _collect_tools_json(self)
        var val = loads(tools_json)
        return val.array_count()

    # ── built-in toolset + policy ────────────────────────────────────────────

    def add_builtin_tools(
        mut self,
        workspace_root: String = "",
        permission: ToolPermission = ToolPermission.read_only(),
    ):
        """Enable the built-in toolset (file/glob/grep/web_fetch + write/bash).

        *workspace_root* confines every file-touching built-in tool to that
        directory (empty = the process CWD).  *permission* is the ceiling
        applied at call time; a tool whose :attr:`ToolSpec.permission`
        exceeds it is refused with a policy error fed back to the LLM.
        """
        self.builtin_enabled = True
        self.tool_root = workspace_root
        self.tool_permission = permission

    def set_tool_permission(mut self, permission: ToolPermission):
        """Raise/lower the permission ceiling applied to built-in tools."""
        self.tool_permission = permission

    def deny_tool(mut self, name: String):
        """Blacklist a tool by name (built-in or MCP): calls are refused.

        Denied calls feed a policy error back to the LLM so it can pick
        another approach, and are recorded in the audit log.
        """
        for d in self.denied_tools:
            if d == name:
                return
        self.denied_tools.append(name)

    def allow_tool(mut self, name: String):
        """Remove a tool from the blacklist."""
        var kept = List[String]()
        for d in self.denied_tools:
            if d != name:
                kept.append(d)
        self.denied_tools = kept^

    def add_tool_pre_hook(mut self, hook: PythonObject):
        """Register a pre-call hook ``(tool_name, arguments_json) -> str``.

        A non-empty return refuses the call (the string is the policy
        error fed back to the LLM).  Hooks run in registration order
        before any tool executes.
        """
        self.tool_pre_hooks.append(hook)

    def add_tool_post_hook(mut self, hook: PythonObject):
        """Register a post-call hook ``(tool_name, arguments_json, result) -> str``.

        The return value replaces the tool result seen by the LLM (return
        the input *result* unchanged to keep it).  Hooks run in
        registration order after a successful built-in or MCP call.
        """
        self.tool_post_hooks.append(hook)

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
        return _run_stream_loop(self, user_message, on_delta)
