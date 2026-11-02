"""LLM Provider extras — multi-vendor providers, token estimation, cost tracking,
and model fallback.

Builds on :class:`nova.llm.provider.OpenAIProvider` (native Flare HTTP — no
Python SDK).  Every type in this module is either pure configuration or pure
logic, so the providers stay ``ImplicitlyCopyable`` and compose freely (e.g.
inside a :class:`FallbackProvider`).

Quick start::

    from nova.llm import (
        deepseek_provider, qwen_provider, ollama_provider,
        FallbackProvider, CostLedger, default_pricing,
    )

    # Local model first, DeepSeek as the always-on backup.
    var local = ollama_provider()
    var cloud = deepseek_provider()
    var provider = FallbackProvider[type(local), type(cloud)](local, cloud)

    var resp = provider.chat(ChatRequest(model="", messages=msgs))
    var ledger = CostLedger()
    ledger.record(resp, default_pricing())
    print(ledger.summary())
"""

from std.collections import List, Optional
from std.os import getenv
from std.python import Python, PythonObject

from json.prelude import loads, Value
from json.schema import validate as schema_validate
from json.reflection import JsonDeserializable

from nova.llm.types import Message, ChatRequest, ChatResponse, StreamChunk
from nova.http.client import RetryPolicy
from nova.llm.provider import OpenAIProvider
from nova.llm.structured import (
    JsonSchema,
    build_self_correct_message,
    build_invalid_json_message,
)
from nova.http.sse import SseChannel, SseEvent
from nova.http.response import Response


# ══════════════════════════════════════════════════════════════════════════════
# ChatProvider — the contract both built-in and composed providers implement
# ══════════════════════════════════════════════════════════════════════════════


trait ChatProvider:
    """Contract every chat provider implements (chat + stream).

    The two built-in structs in :mod:`nova.llm.provider` (``OpenAIProvider``
    / ``AnthropicProvider``) expose the same two methods; this trait lets
    composed providers (``FallbackProvider``) abstract over them.
    """

    def chat(self, request: ChatRequest) raises -> ChatResponse:
        """Send a non-streaming chat request and return the full response."""
        ...

    def chat_stream(self, request: ChatRequest) raises -> List[StreamChunk]:
        """Stream the reply, collecting all deltas into a list."""
        ...


trait Fallbackable(ChatProvider, Movable, Deinitable):
    """Marker trait: a ``ChatProvider`` that can be composed in a fallback chain.

    Combining ``ChatProvider``, ``Movable`` and ``Deinitable`` in one
    constraint lets :class:`FallbackProvider` transfer ownership of its two
    providers (``Movable``) and implicitly destroy them when the fallback goes
    out of scope (``Deinitable``).  Mojo 1.0b2 trait constraints allow
    only a single trait per type parameter, so the pair is expressed as a
    supertrait list instead.
    """
    ...


# ══════════════════════════════════════════════════════════════════════════════
# OpenAICompatProvider — configuration carrier for OpenAI-compatible endpoints
# ══════════════════════════════════════════════════════════════════════════════


struct OpenAICompatProvider(Fallbackable, Copyable, ImplicitlyCopyable):
    """OpenAI-compatible chat provider for any vendor endpoint.

    Holds the endpoint configuration (base URL, default model, API key env
    var) and builds a transient :class:`OpenAIProvider` per call — the same
    one-shot pattern Flare's module-level ``get``/``post`` helpers use, so the
    struct itself stays trivially copyable and embeddable in
    :class:`FallbackProvider`.

    Args:
        api_key: API key.  When ``""``, read from the ``env_var``
            environment variable at call time.
        base_url: Base URL of the OpenAI-compatible server.
        default_model: Model used when the request leaves it blank.
        timeout_ms: Client connect + read timeout in milliseconds.
        max_retries: Extra attempts on 429/5xx.  ``0`` is the default
            (no retries); a chat call that got no tokens back is safe to
            send again, so retries are allowed on POST here.
        env_var: Environment variable holding the API key when
            ``api_key`` is blank.
    """
    var api_key: String
    var base_url: String
    var default_model: String
    var timeout_ms: Int
    var max_retries: Int
    var env_var: String

    def __init__(
        out self,
        api_key: String = "",
        base_url: String = "https://api.openai.com/v1",
        default_model: String = "gpt-4o",
        timeout_ms: Int = 60_000,
        max_retries: Int = 0,
        env_var: String = "OPENAI_API_KEY",
    ):
        self.api_key = api_key
        self.base_url = base_url
        self.default_model = default_model
        self.timeout_ms = timeout_ms
        self.max_retries = max_retries
        self.env_var = env_var

    def policy(self) -> RetryPolicy:
        """The retry policy its calls run under (see ``max_retries``)."""
        if self.max_retries <= 0:
            return RetryPolicy()
        var p = RetryPolicy.standard()
        p.max_retries = self.max_retries
        return p^

    def _resolve_key(self) raises -> String:
        """Return the configured key, or the env var value when blank."""
        if self.api_key != "":
            return self.api_key
        return getenv(self.env_var, "")

    def _client(self) raises -> OpenAIProvider:
        """Build a transient OpenAI-compatible provider for one call."""
        return OpenAIProvider(
            api_key=self._resolve_key(),
            base_url=self.base_url,
            default_model=self.default_model,
            timeout_ms=self.timeout_ms,
            retry=self.policy(),
        )

    # ── ChatProvider ──────────────────────────────────────────────────────

    def chat(self, request: ChatRequest) raises -> ChatResponse:
        """Send a non-streaming chat request (see ``OpenAIProvider.chat``)."""
        return self._client().chat(request)

    def chat_stream(self, request: ChatRequest) raises -> List[StreamChunk]:
        """Collect the streamed deltas (see ``OpenAIProvider.chat_stream``)."""
        return self._client().chat_stream(request)

    def chat_to_sse(self, request: ChatRequest) raises -> SseChannel:
        """Stream the reply as Nova SSE events (see ``OpenAIProvider``)."""
        return self._client().chat_to_sse(request)

    def chat_to_sse_stream(self, request: ChatRequest) raises -> Response:
        """True streaming: forward each delta as the model produces it.

        Delegates to :meth:`OpenAIProvider.chat_to_sse_stream` — a
        pull-driven SSE ``Response`` over ``HttpClient.post_streaming``.
        """
        return self._client().chat_to_sse_stream(request)

    @staticmethod
    def build_payload(
        request: ChatRequest, default_model: String, stream: Bool
    ) raises -> String:
        """Build the OpenAI ``chat/completions`` request JSON.

        Delegates to :meth:`OpenAIProvider.build_payload` so unit tests can
        assert the wire mapping directly without a network.
        """
        return OpenAIProvider.build_payload(request, default_model, stream)


# ══════════════════════════════════════════════════════════════════════════════
# Convenience factories — one per vendor, with sensible defaults
# ══════════════════════════════════════════════════════════════════════════════


def deepseek_provider(api_key: String = "", timeout_ms: Int = 60_000) -> OpenAICompatProvider:
    """DeepSeek (OpenAI-compatible) provider.

    Reads ``DEEPSEEK_API_KEY`` from the environment when *api_key* is blank.
    Default model: ``deepseek-chat``.
    """
    return OpenAICompatProvider(
        api_key=api_key,
        base_url="https://api.deepseek.com",
        default_model="deepseek-chat",
        timeout_ms=timeout_ms,
        env_var="DEEPSEEK_API_KEY",
    )


def qwen_provider(api_key: String = "", timeout_ms: Int = 60_000) -> OpenAICompatProvider:
    """Alibaba Qwen (DashScope compatible-mode) provider.

    Reads ``DASHSCOPE_API_KEY`` from the environment when *api_key* is blank.
    Default model: ``qwen-plus``.
    """
    return OpenAICompatProvider(
        api_key=api_key,
        base_url="https://dashscope.aliyuncs.com/compatible-mode/v1",
        default_model="qwen-plus",
        timeout_ms=timeout_ms,
        env_var="DASHSCOPE_API_KEY",
    )


def gemini_provider(api_key: String = "", timeout_ms: Int = 60_000) -> OpenAICompatProvider:
    """Google Gemini via its OpenAI-compatible endpoint.

    Reads ``GEMINI_API_KEY`` from the environment when *api_key* is blank.
    Default model: ``gemini-2.0-flash``.
    """
    return OpenAICompatProvider(
        api_key=api_key,
        base_url="https://generativelanguage.googleapis.com/v1beta/openai",
        default_model="gemini-2.0-flash",
        timeout_ms=timeout_ms,
        env_var="GEMINI_API_KEY",
    )


def mistral_provider(api_key: String = "", timeout_ms: Int = 60_000) -> OpenAICompatProvider:
    """Mistral AI (OpenAI-compatible) provider.

    Reads ``MISTRAL_API_KEY`` from the environment when *api_key* is blank.
    Default model: ``mistral-large-latest``.
    """
    return OpenAICompatProvider(
        api_key=api_key,
        base_url="https://api.mistral.ai/v1",
        default_model="mistral-large-latest",
        timeout_ms=timeout_ms,
        env_var="MISTRAL_API_KEY",
    )


def ollama_provider(base_url: String = "http://localhost:11434/v1", timeout_ms: Int = 60_000) -> OpenAICompatProvider:
    """Local Ollama (OpenAI-compatible) provider — no API key needed.

    Default model: ``llama3.1`` (override via ``ChatRequest.model`` or
    construct ``OpenAICompatProvider`` directly with your installed model).
    """
    return OpenAICompatProvider(
        api_key="",
        base_url=base_url,
        default_model="llama3.1",
        timeout_ms=timeout_ms,
        env_var="",
    )


# ══════════════════════════════════════════════════════════════════════════════
# Token estimation
# ══════════════════════════════════════════════════════════════════════════════


def estimate_tokens(text: String) raises -> Int:
    """Estimate the token count of *text*.

    Approximation: 4 ASCII characters ~ 1 token; every non-ASCII codepoint
    (CJK, emoji, ...) ~ 1 token.  Fast, offline and deterministic — good
    enough for cost accounting and rate-limit budgeting (not a substitute
    for a real tokenizer like tiktoken).
    """
    var ascii_chars = 0
    var other_chars = 0
    for cp in text.codepoint_slices():
        var s = String(cp)
        if s.byte_length() == 1:
            ascii_chars += 1
        else:
            other_chars += 1
    return (ascii_chars + 3) // 4 + other_chars


def estimate_request_tokens(request: ChatRequest) raises -> Int:
    """Estimate the total tokens for a chat request.

    Each message contributes its content estimate plus a fixed per-message
    framing overhead (~4 tokens); ``system`` prompts add a small steering
    surcharge (~4 tokens); non-empty ``tool_call_id`` / ``tool_calls``
    payloads are counted at their content estimate.
    """
    var total = 0
    for i in range(len(request.messages)):
        var m = request.messages[i].copy()
        total += estimate_tokens(m.content)
        total += 4
        if m.role == "system":
            total += 4
        if m.tool_call_id != "":
            total += estimate_tokens(m.tool_call_id)
        if m.tool_calls != "":
            total += estimate_tokens(m.tool_calls)
    return total


# ══════════════════════════════════════════════════════════════════════════════
# Cost tracking
# ══════════════════════════════════════════════════════════════════════════════


struct ModelPricing(Movable, Copyable, ImplicitlyCopyable):
    """Per-model USD pricing, expressed per 1M tokens.

    Args:
        model: Model name as returned in ``ChatResponse.model``.
        input_per_mtok: USD per 1M input (prompt) tokens.
        output_per_mtok: USD per 1M output (completion) tokens.
    """
    var model: String
    var input_per_mtok: Float64
    var output_per_mtok: Float64

    def __init__(
        out self,
        model: String = "",
        input_per_mtok: Float64 = 0.0,
        output_per_mtok: Float64 = 0.0,
    ):
        self.model = model
        self.input_per_mtok = input_per_mtok
        self.output_per_mtok = output_per_mtok


def default_pricing() raises -> List[ModelPricing]:
    """Default list prices (USD per 1M tokens) for common models.

    Values are approximate public list prices from vendor pricing pages —
    treat them as sane defaults and override with your own negotiated rates
    (build your own ``List[ModelPricing]`` for that).
    """
    var out = List[ModelPricing]()
    out.append(ModelPricing(model="gpt-4o", input_per_mtok=2.50, output_per_mtok=10.00))
    out.append(ModelPricing(model="gpt-4o-mini", input_per_mtok=0.15, output_per_mtok=0.60))
    out.append(ModelPricing(model="gpt-4.1", input_per_mtok=2.00, output_per_mtok=8.00))
    out.append(ModelPricing(model="claude-sonnet-4", input_per_mtok=3.00, output_per_mtok=15.00))
    out.append(ModelPricing(model="claude-opus-4", input_per_mtok=15.00, output_per_mtok=75.00))
    out.append(ModelPricing(model="deepseek-chat", input_per_mtok=0.27, output_per_mtok=1.10))
    out.append(ModelPricing(model="deepseek-reasoner", input_per_mtok=0.55, output_per_mtok=2.19))
    out.append(ModelPricing(model="qwen-plus", input_per_mtok=0.80, output_per_mtok=2.00))
    out.append(ModelPricing(model="qwen-turbo", input_per_mtok=0.15, output_per_mtok=0.60))
    out.append(ModelPricing(model="gemini-2.0-flash", input_per_mtok=0.10, output_per_mtok=0.40))
    out.append(ModelPricing(model="gemini-1.5-pro", input_per_mtok=1.25, output_per_mtok=5.00))
    out.append(ModelPricing(model="mistral-large-latest", input_per_mtok=2.00, output_per_mtok=6.00))
    return out^


struct CostEntry(Movable, Copyable, ImplicitlyCopyable):
    """One recorded call's usage and USD cost."""
    var model: String
    var prompt_tokens: Int
    var completion_tokens: Int
    var cost: Float64

    def __init__(
        out self,
        model: String = "",
        prompt_tokens: Int = 0,
        completion_tokens: Int = 0,
        cost: Float64 = 0.0,
    ):
        self.model = model
        self.prompt_tokens = prompt_tokens
        self.completion_tokens = completion_tokens
        self.cost = cost


struct CostLedger(Movable):
    """Accumulates per-call token usage and USD cost across a session.

    Use one ledger per agent run / request to track LLM spend, e.g.::

        var ledger = CostLedger()
        ledger.record(resp, default_pricing())
        print(ledger.summary())
    """
    var _entries: List[CostEntry]

    def __init__(out self):
        self._entries = List[CostEntry]()

    def lookup_pricing(self, model: String, pricing: List[ModelPricing]) raises -> ModelPricing:
        """Find pricing for *model*; unknown models return $0 pricing."""
        for i in range(len(pricing)):
            if pricing[i].model == model:
                return pricing[i].copy()
        return ModelPricing(model=model)

    def record(mut self, resp: ChatResponse, pricing: List[ModelPricing]) raises -> Float64:
        """Record one response's usage; returns the USD cost of the call.

        Cost is ``prompt_tokens * input_per_mtok + completion_tokens *
        output_per_mtok`` (per 1M tokens, so divided by 1_000_000).
        """
        var p = self.lookup_pricing(resp.model, pricing)
        var cost = (
            Float64(resp.prompt_tokens) * p.input_per_mtok
            + Float64(resp.completion_tokens) * p.output_per_mtok
        ) / 1_000_000.0
        self._entries.append(
            CostEntry(
                model=resp.model,
                prompt_tokens=resp.prompt_tokens,
                completion_tokens=resp.completion_tokens,
                cost=cost,
            )
        )
        return cost

    def total_cost(self) raises -> Float64:
        """Sum of all recorded call costs in USD."""
        var total = 0.0
        for i in range(len(self._entries)):
            total += self._entries[i].cost
        return total

    def total_prompt_tokens(self) raises -> Int:
        """Sum of all recorded prompt tokens."""
        var total = 0
        for i in range(len(self._entries)):
            total += self._entries[i].prompt_tokens
        return total

    def total_completion_tokens(self) raises -> Int:
        """Sum of all recorded completion tokens."""
        var total = 0
        for i in range(len(self._entries)):
            total += self._entries[i].completion_tokens
        return total

    def call_count(self) raises -> Int:
        """Number of recorded calls."""
        return len(self._entries)

    def summary(self) raises -> String:
        """Human-readable summary.
        e.g.:
            gpt-4o: 10+5 tokens · $0.000075; total $0.000075 (2 calls).
        """
        var parts = List[String]()
        var total = 0.0
        for i in range(len(self._entries)):
            var e = self._entries[i].copy()
            total += e.cost
            var cost_str = String(
                Python.import_module("builtins").format(
                    PythonObject(e.cost), PythonObject(".6f")
                )
            )
            parts.append(
                e.model
                + ": "
                + String(e.prompt_tokens)
                + "+"
                + String(e.completion_tokens)
                + " tokens · $"
                + cost_str
            )
        var line = ""
        for i in range(len(parts)):
            if i > 0:
                line += "; "
            line += parts[i]
        var total_str = String(
            Python.import_module("builtins").format(
                PythonObject(total), PythonObject(".6f")
            )
        )
        line += "; total $" + total_str + " (" + String(len(self._entries)) + " calls)"
        return line^


# ══════════════════════════════════════════════════════════════════════════════
# FallbackProvider — primary → backup composition
# ══════════════════════════════════════════════════════════════════════════════


struct FallbackProvider[P0: Fallbackable, P1: Fallbackable](ChatProvider, Movable):
    """Try *primary* first; on any error fall back to *backup*.

    Composes any two ``ChatProvider`` implementations — e.g. a local Ollama
    model as primary with DeepSeek as the always-on backup::

        var local = ollama_provider()
        var cloud = deepseek_provider()
        var provider = FallbackProvider[type(local), type(cloud)](local, cloud)
        var resp = provider.chat(ChatRequest(model="", messages=msgs))

    Both ``chat`` and ``chat_stream`` are covered; the failing provider's
    error is swallowed and the backup is tried instead.

    Args:
        primary: The preferred provider (tried first).
        backup: The provider used when *primary* raises.
    """
    var primary: Self.P0
    var backup: Self.P1

    def __init__(out self, var primary: Self.P0, var backup: Self.P1):
        self.primary = primary^
        self.backup = backup^

    def chat(self, request: ChatRequest) raises -> ChatResponse:
        """Primary chat; falls back to backup on any error."""
        try:
            return self.primary.chat(request)
        except:
            return self.backup.chat(request)

    def chat_stream(self, request: ChatRequest) raises -> List[StreamChunk]:
        """Primary stream; falls back to backup on any error."""
        try:
            return self.primary.chat_stream(request)
        except:
            return self.backup.chat_stream(request)


# ══════════════════════════════════════════════════════════════════════════════
# Structured / typed output — schema-constrained chat with self-correction
# ══════════════════════════════════════════════════════════════════════════════


struct StructuredResult[T: JsonDeserializable & Movable & Deinitable]:
    """A schema-valid typed completion plus the raw response.

    ``chat_structured`` returns this so callers get both the decoded value
    and the provider's raw response (for cost/token tracking or audit).

    Args:
        value: The decoded typed value (via ``T.from_json_value``).
        response: The raw :class:`ChatResponse` that validated.
        attempts: Total chat calls made (1 = validated on the first try;
            >1 means self-correction fired).
    """
    var value: Self.T
    var response: ChatResponse
    var attempts: Int

    def __init__(
        out self, var value: Self.T, var response: ChatResponse, attempts: Int
    ):
        self.value = value^
        self.response = response^
        self.attempts = attempts


def _extract_structured_json(resp: ChatResponse) raises -> String:
    """Extract the model's JSON payload from a completion.

    OpenAI ``json_schema`` mode returns the JSON directly in ``content``;
    OpenAI function calling and Anthropic forced ``tool_use`` structured
    output return it inside a tool call's ``function.arguments``.  This
    tries ``content`` first, then the first tool call's arguments.
    """
    if resp.content != "":
        try:
            var cv = loads(resp.content)
            if cv.is_object() or cv.is_array():
                return resp.content
        except:
            pass
    if resp.tool_calls != "":
        try:
            var tcv = loads(resp.tool_calls)
            if tcv.is_array() and tcv.array_count() > 0:
                var first = tcv[0].copy()
                if first.is_object():
                    var fn_obj = first["function"]
                    if fn_obj.is_object():
                        return fn_obj["arguments"].string_value()
        except:
            pass
    return resp.content


def chat_structured[
    T: JsonDeserializable & Movable & Deinitable,
    P: ChatProvider,
](
    client: P,
    request: ChatRequest,
    schema: JsonSchema,
    max_retries: Int = 3,
) raises -> StructuredResult[T]:
    """Chat with a JSON Schema constraint and decode the result into ``T``.

    Attaches *schema* to the request as ``response_format``, calls
    ``client.chat``, and validates the completion against the schema.  On a
    mismatch the assistant's raw output plus a self-correction message
    (the schema and the exact validation errors) are appended to the
    conversation and the call is retried — up to ``max_retries`` extra
    attempts.  The first schema-valid response is decoded via
    ``T.from_json_value``.

    Works with any :class:`ChatProvider`: OpenAI natively, Anthropic via a
    forced ``tool_use`` call, and any ``OpenAICompatProvider`` /
    ``FallbackProvider``.

    Args:
        client: Any ``ChatProvider`` implementation.
        request: The chat request (its ``response_format`` is overwritten
            from *schema*).
        schema: The JSON Schema the model's output must satisfy.
        max_retries: Extra attempts after the first validation failure
            (default 3).

    Returns:
        A :class:`StructuredResult` with the decoded value, the raw
        response, and the attempt count.

    Raises:
        Error: If no attempt produced schema-valid JSON (or ``T`` could
            not be decoded).
    """
    var work = request.copy()
    work.response_format = schema.to_response_format()

    var schema_val = schema.to_value()
    var attempts = 0
    var last_error = "no schema-valid response"
    while attempts <= max_retries:
        attempts += 1
        var resp = client.chat(work)
        var raw = _extract_structured_json(resp)
        var doc = loads("null")
        var parse_failed = False
        try:
            doc = loads(raw)
        except:
            parse_failed = True
        if parse_failed:
            work.messages.append(Message.assistant(resp.content))
            work.messages.append(build_invalid_json_message())
            continue
        var result = schema_validate(doc, schema_val)
        if result.valid:
            var typed = T.from_json_value(doc)
            return StructuredResult[T](typed^, resp^, attempts)
        work.messages.append(Message.assistant(resp.content))
        work.messages.append(
            build_self_correct_message(result.errors, schema.to_json())
        )
    raise Error(
        "chat_structured: " + last_error + " after " + String(attempts)
        + " attempt(s) against schema " + schema.to_json()
    )
