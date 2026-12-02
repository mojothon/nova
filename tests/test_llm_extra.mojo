"""Unit tests for nova.llm.extra — multi-vendor providers, token estimation,
cost tracking, and fallback composition.

Validates (all offline, no network):
- OpenAICompatProvider construction (defaults + custom + env key resolution)
- Vendor factory functions (deepseek/qwen/gemini/mistral/ollama defaults)
- OpenAI-compatible payload mapping via build_payload passthrough
- estimate_tokens / estimate_request_tokens
- CostLedger cost math (gpt-4o prices), totals, unknown-model handling, summary
- FallbackProvider: primary-down → backup, primary-ok → no fallback, streams

Run: pixi run mojo run -I src tests/test_llm_extra.mojo
"""

from std.collections import List, Optional
from std.testing import assert_equal
from std.python import Python, PythonObject
from nova.agent.types import _LlmReply

from json.prelude import Value
from json.reflection import JsonDeserializable
from nova.llm.structured import JsonSchema
from nova.llm.types import Message, ChatRequest, ChatResponse, StreamChunk
from nova.llm.max_engine import _messages_to_prompt
from nova.llm.extra import (
    ChatProvider,
    Fallbackable,
    _extract_structured_json,
    OpenAICompatProvider,
    deepseek_provider,
    qwen_provider,
    gemini_provider,
    mistral_provider,
    ollama_provider,
    estimate_tokens,
    estimate_request_tokens,
    ModelPricing,
    default_pricing,
    CostLedger,
    FallbackProvider,
    chat_structured,
)


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def assert_close(actual: Float64, expected: Float64, msg: String = "") raises:
    """Float64 comparison with a tiny epsilon (cost math is binary-inexact)."""
    if abs(actual - expected) > 1e-12:
        var detail = msg if msg != "" else "float not close"
        raise Error(
            detail + ": got " + String(actual) + " expected " + String(expected)
        )


# ══════════════════════════════════════════════════════════════════════════════
# Stub providers for FallbackProvider tests (module-level, thin, offline)
# ══════════════════════════════════════════════════════════════════════════════


struct _FailingProvider(Copyable, Fallbackable, ImplicitlyCopyable):
    """Always raises — simulates an unreachable/errored upstream."""

    def __init__(out self):
        pass

    def chat(self, request: ChatRequest) raises -> ChatResponse:
        raise Error("primary down")

    def chat_stream(self, request: ChatRequest) raises -> List[StreamChunk]:
        raise Error("primary down")


struct _OkProvider(Copyable, Fallbackable, ImplicitlyCopyable):
    """Always returns a fixed response — simulates a healthy upstream."""

    def __init__(out self):
        pass

    def chat(self, request: ChatRequest) raises -> ChatResponse:
        return ChatResponse(
            content="ok-from-backup", model="ok-model", finish_reason="stop"
        )

    def chat_stream(self, request: ChatRequest) raises -> List[StreamChunk]:
        var chunks = List[StreamChunk]()
        chunks.append(StreamChunk(content="hello", finish_reason=""))
        chunks.append(StreamChunk(content="", finish_reason="stop"))
        return chunks^


# ══════════════════════════════════════════════════════════════════════════════
# Test 1: OpenAICompatProvider construction
# ══════════════════════════════════════════════════════════════════════════════


def test_agent_reply_converters() raises:
    """``_LlmReply.from_chat_response`` / ``from_stream_chunks``.

    Both converters had no direct witness: the run loop only ever
    saw their OUTPUT through a live provider.  The 0 -> -1 token
    mapping is the offline-estimate trigger (a mutant keeping 0
    changes the estimate path), and the stream assembler's "last
    non-empty finish reason" contract decides why a run ended.
    """
    # a real usage report is carried through unchanged
    var full = _LlmReply.from_chat_response(
        ChatResponse(
            content="hi",
            model="m",
            finish_reason="stop",
            prompt_tokens=10,
            completion_tokens=5,
        )
    )
    assert_true(
        full.prompt_tokens == 10 and full.completion_tokens == 5,
        "reported usage is carried through",
    )

    # a response without usage maps 0 -> -1 in BOTH fields: the run
    # loop's offline estimate only triggers on -1
    var bare = _LlmReply.from_chat_response(
        ChatResponse(content="hi", model="m", finish_reason="stop")
    )
    assert_true(
        bare.prompt_tokens == -1 and bare.completion_tokens == -1,
        "missing usage becomes the -1 estimate flag",
    )

    # the stream assembler concatenates deltas and keeps the LAST
    # non-empty finish reason
    var chunks = List[StreamChunk]()
    chunks.append(StreamChunk(content="He", finish_reason=""))
    chunks.append(StreamChunk(content="llo", finish_reason=""))
    chunks.append(StreamChunk(content="", finish_reason="stop"))
    var streamed = _LlmReply.from_stream_chunks(chunks)
    assert_true(streamed.content == "Hello", "the deltas concatenate")
    assert_true(
        streamed.finish_reason == "stop", "the last non-empty finish wins"
    )
    assert_true(
        streamed.prompt_tokens == -1 and streamed.completion_tokens == -1,
        "streams never report usage (always the estimate flag)",
    )

    # a trailing empty finish must NOT clobber the real one
    var chunks2 = List[StreamChunk]()
    chunks2.append(StreamChunk(content="x", finish_reason="stop"))
    chunks2.append(StreamChunk(content="", finish_reason=""))
    var streamed2 = _LlmReply.from_stream_chunks(chunks2)
    assert_true(
        streamed2.finish_reason == "stop", "an empty trailing finish is ignored"
    )

    # empty tool_calls json yields an empty list; a real payload
    # parses with the arguments string carried VERBATIM
    assert_true(
        len(_LlmReply.from_stream_chunks(List[StreamChunk]()).tool_calls) == 0,
        "no tool calls json -> no calls",
    )
    var tc = _LlmReply.from_stream_chunks(
        List[StreamChunk](),
        (
            '[{"id": "call_1", "type": "function", "function": {"name":'
            ' "read_file", "arguments": "{\\"path\\": \\"a.txt\\"}"}}]'
        ),
    )
    assert_true(len(tc.tool_calls) == 1, "the payload parses into one call")
    assert_true(
        tc.tool_calls[0].name == "read_file", "the function name is read"
    )
    assert_true(tc.tool_calls[0].id == "call_1", "the call id is read")
    assert_true(
        tc.tool_calls[0].arguments.find("a.txt") >= 0,
        "the arguments string is carried verbatim",
    )
    # A tool_call WITHOUT a "function" key degrades to empty name/args
    # instead of raising — the _object_has guard must actually match
    # (a key-equality flip makes every multi-key object claim it has
    # "function" and the direct tc["function"] read raises).
    var bare_call = _LlmReply.from_stream_chunks(
        List[StreamChunk](),
        '[{"id": "call_2", "type": "function"}]',
    )
    assert_true(len(bare_call.tool_calls) == 1, "the bare call still parses")
    assert_true(
        bare_call.tool_calls[0].name == ""
        and bare_call.tool_calls[0].arguments == "",
        "a call without a function object carries empty name/args",
    )

    print("[OK] test_agent_reply_converters")


def test_compat_provider_defaults() raises:
    """OpenAICompatProvider defaults."""
    var p = OpenAICompatProvider()
    assert_true(p.default_model == "gpt-4o", "default model gpt-4o")
    assert_true(p.base_url == "https://api.openai.com/v1", "default base_url")
    assert_true(p.env_var == "OPENAI_API_KEY", "default env var")


def test_compat_provider_custom() raises:
    """OpenAICompatProvider with custom settings."""
    var p = OpenAICompatProvider(
        api_key="sk-x",
        base_url="http://localhost:11434/v1",
        default_model="llama3.1",
        env_var="LOCAL_KEY",
    )
    assert_true(p.api_key == "sk-x", "api key kept")
    assert_true(p.base_url == "http://localhost:11434/v1", "custom base_url")
    assert_true(p.default_model == "llama3.1", "custom model")
    assert_true(p.timeout_ms == 60_000, "default timeout")


def test_compat_provider_key_resolution() raises:
    """Blank api_key falls back to the env var (unset → empty, no crash)."""
    var p = OpenAICompatProvider(env_var="NOVA_TEST_DOES_NOT_EXIST")
    var key = p._resolve_key()
    assert_true(key == "", "unset env var yields empty key")


# ══════════════════════════════════════════════════════════════════════════════
# Test 2: Vendor factory functions
# ══════════════════════════════════════════════════════════════════════════════


def test_deepseek_factory() raises:
    var p = deepseek_provider()
    assert_true(p.base_url == "https://api.deepseek.com", "deepseek base_url")
    assert_true(p.default_model == "deepseek-chat", "deepseek model")
    assert_true(p.env_var == "DEEPSEEK_API_KEY", "deepseek env var")


def test_qwen_factory() raises:
    var p = qwen_provider()
    assert_true(
        p.base_url == "https://dashscope.aliyuncs.com/compatible-mode/v1",
        "qwen base_url",
    )
    assert_true(p.default_model == "qwen-plus", "qwen model")
    assert_true(p.env_var == "DASHSCOPE_API_KEY", "qwen env var")


def test_gemini_factory() raises:
    var p = gemini_provider()
    assert_true(p.default_model == "gemini-2.0-flash", "gemini model")
    assert_true(p.env_var == "GEMINI_API_KEY", "gemini env var")


def test_mistral_factory() raises:
    var p = mistral_provider()
    assert_true(p.default_model == "mistral-large-latest", "mistral model")
    assert_true(p.env_var == "MISTRAL_API_KEY", "mistral env var")


def test_ollama_factory() raises:
    var p = ollama_provider()
    assert_true(p.base_url == "http://localhost:11434/v1", "ollama base_url")
    assert_true(p.default_model == "llama3.1", "ollama model")
    assert_true(p.env_var == "", "ollama no key env var")
    assert_true(p.api_key == "", "ollama no key")


# ══════════════════════════════════════════════════════════════════════════════
# Test 3: OpenAI-compatible payload mapping (build_payload passthrough)
# ══════════════════════════════════════════════════════════════════════════════


def test_payload_basic() raises:
    """Payload carries model, messages and stream flag."""
    var msgs = List[Message]()
    msgs.append(Message.system("Be concise"))
    msgs.append(Message.user("Hi"))
    var req = ChatRequest(model="deepseek-chat", messages=msgs, stream=False)
    var body = OpenAICompatProvider.build_payload(req, "fallback-model", False)
    assert_true(
        body.find('"model":"deepseek-chat"') >= 0, "model present: " + body
    )
    assert_true(body.find('"role":"system"') >= 0, "system role present")
    assert_true(body.find('"role":"user"') >= 0, "user role present")
    assert_true(body.find('"stream":false') >= 0, "stream false")


def test_payload_default_model() raises:
    """Blank request model uses the default."""
    var req = ChatRequest(model="")
    var body = OpenAICompatProvider.build_payload(req, "qwen-plus", True)
    assert_true(body.find('"model":"qwen-plus"') >= 0, "default model used")
    assert_true(body.find('"stream":true') >= 0, "stream true")


def test_payload_tool_message() raises:
    """Tool message maps with tool_call_id; assistant tool_calls pass through.
    """
    var msgs = List[Message]()
    msgs.append(Message(role="tool", content="result", tool_call_id="call_1"))
    msgs.append(
        Message(
            role="assistant",
            content="",
            tool_calls='[{"id":"call_1","type":"function"}]',
        )
    )
    var req = ChatRequest(model="gpt-4o", messages=msgs)
    var body = OpenAICompatProvider.build_payload(req, "gpt-4o", False)
    assert_true(
        body.find('"tool_call_id":"call_1"') >= 0, "tool_call_id present"
    )
    assert_true(body.find('"tool_calls":[{') >= 0, "tool_calls passthrough")


def test_payload_tools_schema() raises:
    """OpenAICompatProvider forwards the tools schema (agent channel)."""
    var msgs = List[Message]()
    msgs.append(Message.user("What is 1 + 2?"))
    var req = ChatRequest(
        model="gpt-4o",
        messages=msgs,
        tools='[{"type":"function","function":{"name":"add"}}]',
    )
    var body = OpenAICompatProvider.build_payload(req, "gpt-4o", False)
    assert_true(
        body.find('"tools":[{"type":"function"') >= 0, "tools schema: " + body
    )


# ══════════════════════════════════════════════════════════════════════════════
# Test 4: Token estimation
# ══════════════════════════════════════════════════════════════════════════════


def test_max_engine_prompt_flatten_and_helper_ns() raises:
    """The MAX-engine offline surface: prompt flattening + helper module.

    ``_messages_to_prompt`` is the input surface of the in-process
    engine — the prompt is what the model actually sees — and had no
    witness (every test of the engine needs a real model, so the pure
    part never ran).  The role prefix, the empty-role default and the
    exact separator/newline are pinned by exact equality.  (The helper
    module itself exec's ``max.pipelines`` + numpy at build time — too
    heavy for the embedded interpreter; its identity contract is
    exercised by the live engine suites.)
    """
    var msgs = List[Message]()
    msgs.append(Message(role="", content="hi"))
    msgs.append(Message(role="system", content="be brief"))
    msgs.append(Message(role="assistant", content="hello"))
    assert_true(
        _messages_to_prompt(msgs)
        == "user: hi\nsystem: be brief\nassistant: hello\n",
        "the prompt keeps role prefixes and exact separators, got '"
        + _messages_to_prompt(msgs)
        + "'",
    )

    var empty = List[Message]()
    empty.append(Message(role="", content="only content"))
    assert_true(
        _messages_to_prompt(empty) == "user: only content\n",
        "an empty role defaults to user",
    )

    print("[OK] test_max_engine_prompt_flatten_and_helper_ns passed")


def test_estimate_tokens_ascii() raises:
    """4 ASCII chars ≈ 1 token, rounded up."""
    assert_true(estimate_tokens("") == 0, "empty → 0")
    assert_true(estimate_tokens("Hello world") == 3, "11 ascii → 3")
    assert_true(estimate_tokens("Hello") == 2, "5 ascii → 2")


def test_estimate_tokens_unicode() raises:
    """Non-ASCII codepoints count 1 each."""
    assert_true(estimate_tokens("你好世界") == 4, "4 CJK → 4")
    assert_true(estimate_tokens("Hi 你好") == 3, "mixed → 1 ascii token + 2")


# ══════════════════════════════════════════════════════════════════════════════
# Test 5: Request token estimation
# ══════════════════════════════════════════════════════════════════════════════


def test_estimate_request_tokens_basic() raises:
    """Single user message: content + 4 framing overhead."""
    var msgs = List[Message]()
    msgs.append(Message.user("Hello"))
    var req = ChatRequest(model="x", messages=msgs)
    # "Hello" → 2 tokens + 4 overhead = 6
    assert_true(estimate_request_tokens(req) == 6, "single user msg → 6")


def test_estimate_request_tokens_system() raises:
    """System message adds a steering surcharge."""
    var msgs = List[Message]()
    msgs.append(Message.system("Be concise"))  # 10 chars → 3 tokens + 4 + 4
    var req = ChatRequest(model="x", messages=msgs)
    assert_true(estimate_request_tokens(req) == 11, "system msg → 11")


# ══════════════════════════════════════════════════════════════════════════════
# Test 6: Cost ledger
# ══════════════════════════════════════════════════════════════════════════════


def test_estimate_request_tokens_tool_payloads() raises:
    """The two tool-payload branches of the request estimator.

    ``estimate_request_tokens`` adds a message's tool_call_id and
    tool_calls payload at their content estimate — but only user/system
    messages were ever estimated, so both ``if`` branches had no
    witness.  The 4-ASCII rounding boundary is pinned too: exactly 4
    chars must round to 1 token and 8 to 2 (a changed ceiling breaks
    both).
    """
    # 1. role="tool": content + framing + the tool_call_id estimate.
    var msgs = List[Message]()
    msgs.append(Message(role="tool", content="result", tool_call_id="call_1"))
    var req = ChatRequest(model="x", messages=msgs)
    # "result" → 2, framing +4, "call_1" → 2
    assert_true(estimate_request_tokens(req) == 8, "tool msg → 8")

    # 2. assistant tool_calls payload counted at its content estimate.
    var msgs2 = List[Message]()
    msgs2.append(Message(role="assistant", content="", tool_calls='["a","b"]'))
    var req2 = ChatRequest(model="x", messages=msgs2)
    # content "" → 0, framing +4, '["a","b"]' (9 ascii) → 3
    assert_true(estimate_request_tokens(req2) == 7, "tool_calls msg → 7")

    # 3. the ASCII rounding boundary: 4 chars → 1, 8 chars → 2.
    assert_true(estimate_tokens("abcd") == 1, "exactly 4 ascii → 1")
    assert_true(estimate_tokens("abcdefgh") == 2, "exactly 8 ascii → 2")


def test_cost_ledger_single() raises:
    """GPT-4o: 10 prompt (2.5/1M) + 5 completion (10/1M) → $0.000075."""
    var ledger = CostLedger()
    var resp = ChatResponse(
        content="x", model="gpt-4o", prompt_tokens=10, completion_tokens=5
    )
    var cost = ledger.record(resp, default_pricing())
    # (10 * 2.5 + 5 * 10) / 1e6 = 75e-6
    assert_true(cost == 0.000075, "single call cost")
    assert_true(ledger.total_cost() == 0.000075, "total equals single call")
    assert_true(ledger.total_prompt_tokens() == 10, "prompt tokens")
    assert_true(ledger.total_completion_tokens() == 5, "completion tokens")
    assert_true(ledger.call_count() == 1, "one call recorded")


def test_cost_ledger_accumulates() raises:
    """Two calls accumulate cost and tokens."""
    var ledger = CostLedger()
    var r1 = ChatResponse(
        content="a", model="gpt-4o", prompt_tokens=10, completion_tokens=5
    )
    var r2 = ChatResponse(
        content="b",
        model="deepseek-chat",
        prompt_tokens=100,
        completion_tokens=50,
    )
    _ = ledger.record(r1, default_pricing())
    _ = ledger.record(r2, default_pricing())
    # deepseek-chat: (100 * 0.27 + 50 * 1.10) / 1e6 = (27 + 55) / 1e6 = 82e-6
    var expected = 0.000075 + 0.000082
    assert_close(ledger.total_cost(), expected, "accumulated cost")
    assert_true(ledger.total_prompt_tokens() == 110, "accumulated prompt")
    assert_true(
        ledger.total_completion_tokens() == 55, "accumulated completion"
    )
    assert_true(ledger.call_count() == 2, "two calls")


def test_cost_ledger_unknown_model() raises:
    """Unknown model costs $0 and does not crash."""
    var ledger = CostLedger()
    var resp = ChatResponse(
        content="x",
        model="brand-new-model",
        prompt_tokens=10,
        completion_tokens=5,
    )
    var cost = ledger.record(resp, default_pricing())
    assert_true(cost == 0.0, "unknown model → $0")


def test_cost_ledger_summary() raises:
    """Summary mentions model, per-call cost and call count."""
    var ledger = CostLedger()
    var resp = ChatResponse(
        content="x", model="gpt-4o", prompt_tokens=10, completion_tokens=5
    )
    _ = ledger.record(resp, default_pricing())
    var s = ledger.summary()
    assert_true(s.find("gpt-4o") >= 0, "summary names model")
    assert_true(s.find("0.000075") >= 0, "summary shows cost")
    assert_true(s.find("1 calls") >= 0, "summary shows call count")


def test_compat_provider_key_and_policy() raises:
    """A configured key is used verbatim; max_retries=0 means no retries.

    Two guards on the compat-provider knobs: _resolve_key must return a
    non-blank api_key as-is (flipping the guard makes every request fall
    back to the env var and silently send an empty key), and a
    max_retries=0 config must yield the no-retry default policy — not
    standard() with the field overwritten (which would also switch on
    retry_non_idempotent and the rest of the preset).
    """
    var p = OpenAICompatProvider(api_key="sk-configured")
    assert_true(
        p._resolve_key() == "sk-configured",
        "a configured key is returned verbatim",
    )

    var pol = OpenAICompatProvider(api_key="k", max_retries=0).policy()
    assert_true(pol.max_retries == 0, "max_retries=0 stays 0")
    assert_true(
        not pol.retry_non_idempotent,
        "the zero-retry policy keeps the default non-idempotent guard",
    )


def test_extract_structured_paths() raises:
    """_extract_structured_json tries content first, then tool calls.

    The three-path contract: a valid JSON content wins even when tool
    calls are also present (the flip on the content guard would skip
    straight to the tool-call arm); a non-JSON content falls through to
    the first tool call's function.arguments; and an empty tool-call
    array falls all the way back to content without tripping the
    tcv[0] index.
    """
    var tc_payload = (
        '[{"id": "c1", "type": "function", '
        '"function": {"name": "emit", "arguments": "{\\"n\\": 1}"}}]'
    )
    # valid JSON content + tool calls -> the content wins
    var r1 = _extract_structured_json(
        ChatResponse(content='{"ok": true}', model="m", tool_calls=tc_payload)
    )
    assert_true(r1 == '{"ok": true}', "valid JSON content wins over tool calls")

    # non-JSON content + tool calls -> the first call's arguments
    var r2 = _extract_structured_json(
        ChatResponse(content="not json", model="m", tool_calls=tc_payload)
    )
    assert_true(
        r2.find("n") >= 0 and r2.find(": 1") >= 0,
        "non-JSON content falls through to the tool-call arguments, got: " + r2,
    )

    # non-JSON content + empty tool-call array -> content, no crash
    var r3 = _extract_structured_json(
        ChatResponse(content="plain", model="m", tool_calls="[]")
    )
    assert_true(r3 == "plain", "an empty tool-call array falls back to content")


def test_cost_ledger_summary_join() raises:
    """Two entries join with "; " — no leading separator.

    The i > 0 guard puts the "; " only between entries; flipping it to
    >= 0 prepends a "; " before the first model name.
    """
    var ledger = CostLedger()
    _ = ledger.record(
        ChatResponse(
            content="x", model="gpt-4o", prompt_tokens=10, completion_tokens=5
        ),
        default_pricing(),
    )
    _ = ledger.record(
        ChatResponse(
            content="y",
            model="deepseek-chat",
            prompt_tokens=20,
            completion_tokens=8,
        ),
        default_pricing(),
    )
    var s = ledger.summary()
    assert_true(
        not s.startswith("; "),
        "the summary does not start with a separator: " + s,
    )
    assert_true(
        s.find("gpt-4o") >= 0 and s.find("deepseek-chat") >= 0,
        "both entries are present",
    )


struct Person(JsonDeserializable, Movable):
    """Typed target for the structured retry-boundary probe."""

    var name: String
    var age: Int

    def __init__(out self, name: String, age: Int):
        self.name = name
        self.age = age

    @staticmethod
    def from_json_value(json: Value) raises -> Self:
        return Self(
            name=json["name"].string_value(),
            age=Int(json["age"].int_value()),
        )


def person_schema() raises -> JsonSchema:
    """Person: {name: str, age: int}."""
    return (
        JsonSchema.object("Person")
        .prop("name", JsonSchema.string().min_length(1))
        .prop("age", JsonSchema.integer().minimum(0.0))
    )


def make_request() raises -> ChatRequest:
    var msgs = List[Message]()
    msgs.append(Message.user("Extract the person."))
    return ChatRequest(model="test-model", messages=msgs)


struct _RetryProbeProvider(ChatProvider, Movable):
    """Scripted provider: one invalid-schema response, then a valid one.

    The responses queue lives in a Python list so ``chat`` can consume
    it without mutating Mojo state (same trick as the structured tests).
    """

    var responses: PythonObject
    var _py_len: PythonObject

    def __init__(out self, contents: List[String]) raises:
        var py_list = Python.list()
        for i in range(len(contents)):
            _ = py_list.append(PythonObject(contents[i]))
        self.responses = py_list
        self._py_len = Python.evaluate("lambda l: len(l)")

    def chat(self, request: ChatRequest) raises -> ChatResponse:
        var n = Int(py=self._py_len(self.responses))
        if n == 0:
            return ChatResponse(content="{}", model="test-model")
        var content = String(self.responses.pop(PythonObject(0)))
        return ChatResponse(
            content=content, model="test-model", finish_reason="stop"
        )

    def chat_stream(self, request: ChatRequest) raises -> List[StreamChunk]:
        var resp = self.chat(request)
        var out = List[StreamChunk]()
        out.append(StreamChunk(content=resp.content, finish_reason="stop"))
        return out^


def test_structured_retry_boundary() raises:
    """Max_retries=1 buys exactly one extra attempt.

    A failing first response and a schema-valid second must succeed at
    attempts == 2; shrinking the loop bound (attempts <= max_retries to
    <) would stop after the initial call and raise instead.
    """
    var contents = List[String]()
    contents.append('{"name":1}')
    contents.append('{"name":"D","age":9}')
    var provider = _RetryProbeProvider(contents)
    var result = chat_structured[Person, _RetryProbeProvider](
        provider, make_request(), person_schema(), max_retries=1
    )
    assert_equal(result.attempts, 2)
    assert_equal(result.value.name, "D")


def test_default_pricing_known() raises:
    """Default pricing covers the built-in vendors."""
    var pricing = default_pricing()
    var found = 0
    for i in range(len(pricing)):
        if pricing[i].model == "gpt-4o":
            found += 1
        if pricing[i].model == "deepseek-chat":
            found += 1
        if pricing[i].model == "qwen-plus":
            found += 1
    assert_true(found == 3, "gpt-4o + deepseek-chat + qwen-plus present")


# ══════════════════════════════════════════════════════════════════════════════
# Test 7: FallbackProvider
# ══════════════════════════════════════════════════════════════════════════════


def test_fallback_primary_down() raises:
    """Primary raises → backup answers."""
    var fb = FallbackProvider[_FailingProvider, _OkProvider](
        _FailingProvider(), _OkProvider()
    )
    var resp = fb.chat(ChatRequest())
    assert_true(resp.content == "ok-from-backup", "fallback content")
    assert_true(resp.model == "ok-model", "fallback model")


def test_fallback_primary_ok() raises:
    """Primary succeeds → no fallback (content identical, no error)."""
    var fb = FallbackProvider[_OkProvider, _FailingProvider](
        _OkProvider(), _FailingProvider()
    )
    var resp = fb.chat(ChatRequest())
    assert_true(resp.content == "ok-from-backup", "primary content used")


def test_fallback_primary_down_stream() raises:
    """Streams fall back to the backup provider too."""
    var fb = FallbackProvider[_FailingProvider, _OkProvider](
        _FailingProvider(), _OkProvider()
    )
    var chunks = fb.chat_stream(ChatRequest())
    assert_true(len(chunks) == 2, "two stream chunks from backup")
    assert_true(chunks[0].content == "hello", "first delta")
    assert_true(chunks[1].finish_reason == "stop", "final stop")


def test_fallback_primary_ok_stream() raises:
    """Stream from a healthy primary passes through untouched."""
    var fb = FallbackProvider[_OkProvider, _FailingProvider](
        _OkProvider(), _FailingProvider()
    )
    var chunks = fb.chat_stream(ChatRequest())
    assert_true(len(chunks) == 2, "stream from primary")
    assert_true(chunks[0].content == "hello", "delta from primary")


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_agent_reply_converters")
    tests.append("test_compat_provider_defaults")
    tests.append("test_compat_provider_custom")
    tests.append("test_compat_provider_key_resolution")
    tests.append("test_deepseek_factory")
    tests.append("test_qwen_factory")
    tests.append("test_gemini_factory")
    tests.append("test_mistral_factory")
    tests.append("test_ollama_factory")
    tests.append("test_payload_basic")
    tests.append("test_payload_default_model")
    tests.append("test_payload_tool_message")
    tests.append("test_payload_tools_schema")
    tests.append("test_estimate_tokens_ascii")
    tests.append("test_max_engine_prompt_flatten_and_helper_ns")
    tests.append("test_estimate_tokens_unicode")
    tests.append("test_estimate_request_tokens_basic")
    tests.append("test_estimate_request_tokens_system")
    tests.append("test_estimate_request_tokens_tool_payloads")
    tests.append("test_cost_ledger_single")
    tests.append("test_cost_ledger_accumulates")
    tests.append("test_cost_ledger_unknown_model")
    tests.append("test_cost_ledger_summary")
    tests.append("test_compat_provider_key_and_policy")
    tests.append("test_extract_structured_paths")
    tests.append("test_cost_ledger_summary_join")
    tests.append("test_structured_retry_boundary")
    tests.append("test_default_pricing_known")
    tests.append("test_fallback_primary_down")
    tests.append("test_fallback_primary_ok")
    tests.append("test_fallback_primary_down_stream")
    tests.append("test_fallback_primary_ok_stream")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_agent_reply_converters":
                test_agent_reply_converters()
            if name == "test_compat_provider_defaults":
                test_compat_provider_defaults()
            if name == "test_compat_provider_custom":
                test_compat_provider_custom()
            if name == "test_compat_provider_key_resolution":
                test_compat_provider_key_resolution()
            if name == "test_deepseek_factory":
                test_deepseek_factory()
            if name == "test_qwen_factory":
                test_qwen_factory()
            if name == "test_gemini_factory":
                test_gemini_factory()
            if name == "test_mistral_factory":
                test_mistral_factory()
            if name == "test_ollama_factory":
                test_ollama_factory()
            if name == "test_payload_basic":
                test_payload_basic()
            if name == "test_payload_default_model":
                test_payload_default_model()
            if name == "test_payload_tool_message":
                test_payload_tool_message()
            if name == "test_payload_tools_schema":
                test_payload_tools_schema()
            if name == "test_estimate_tokens_ascii":
                test_estimate_tokens_ascii()
            if name == "test_max_engine_prompt_flatten_and_helper_ns":
                test_max_engine_prompt_flatten_and_helper_ns()
            if name == "test_estimate_tokens_unicode":
                test_estimate_tokens_unicode()
            if name == "test_estimate_request_tokens_basic":
                test_estimate_request_tokens_basic()
            if name == "test_estimate_request_tokens_system":
                test_estimate_request_tokens_system()
            if name == "test_estimate_request_tokens_tool_payloads":
                test_estimate_request_tokens_tool_payloads()
            if name == "test_cost_ledger_single":
                test_cost_ledger_single()
            if name == "test_cost_ledger_accumulates":
                test_cost_ledger_accumulates()
            if name == "test_cost_ledger_unknown_model":
                test_cost_ledger_unknown_model()
            if name == "test_cost_ledger_summary":
                test_cost_ledger_summary()
            if name == "test_compat_provider_key_and_policy":
                test_compat_provider_key_and_policy()
            if name == "test_extract_structured_paths":
                test_extract_structured_paths()
            if name == "test_cost_ledger_summary_join":
                test_cost_ledger_summary_join()
            if name == "test_structured_retry_boundary":
                test_structured_retry_boundary()
            if name == "test_default_pricing_known":
                test_default_pricing_known()
            if name == "test_fallback_primary_down":
                test_fallback_primary_down()
            if name == "test_fallback_primary_ok":
                test_fallback_primary_ok()
            if name == "test_fallback_primary_down_stream":
                test_fallback_primary_down_stream()
            if name == "test_fallback_primary_ok_stream":
                test_fallback_primary_ok_stream()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
