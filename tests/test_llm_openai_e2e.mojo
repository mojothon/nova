"""Tests for the OpenAI LLM provider (native HTTP — no Python SDK).

Two layers:

1. Unit tests (no network): OpenAI message-format mapping
   (``build_payload``), response parsing (``ChatResponse.from_openai_json``)
   and SSE frame parsing (``StreamChunk.from_openai_sse``).
2. End-to-end tests: spawns ``tests/openai_mock_server.py`` and drives a
   real ``OpenAIProvider`` over HTTP — non-streaming chat, streaming chat,
   SSE channel output, and auth failure (bad Bearer key).

Run: mojo run -I src tests/test_llm_openai_e2e.mojo
"""

from std.collections import List
from std.python import Python, PythonObject
from json.prelude import loads

from nova.http.cancel import Cancel

from nova.llm import (
    Message,
    ChatRequest,
    ChatResponse,
    StreamChunk,
    OpenAIProvider,
)
from nova.llm.provider import (
    _anthropic_delta_text,
    _extract_anthropic_usage,
    _parse_anthropic_sse,
    _parse_openai_sse,
    _usage_wire,
)
from nova.llm.types import _object_has


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _set_sys(key: String, value: PythonObject) raises:
    var sys = Python.import_module("sys")
    Python.evaluate("lambda s, k, v: s.__setattr__(k, v)")(
        sys, PythonObject(key), value
    )


def _get_sys(key: String) raises -> PythonObject:
    var sys = Python.import_module("sys")
    return Python.evaluate("lambda s, k: s.__getattribute__(k)")(
        sys, PythonObject(key)
    )


def _has_sys(key: String) raises -> Bool:
    var sys = Python.import_module("sys")
    var has = Python.evaluate("lambda s, k: int(hasattr(s, k))")(
        sys, PythonObject(key)
    )
    return Int(py=has) == 1


def _start_mock_server() raises:
    """Spawn openai_mock_server.py in direct mode with key auth.

    Uses ``sys.executable`` (the interpreter Mojo's Python interop is
    already running on) so the spawn works even when the test binary
    runs outside the pixi environment.  Child stderr is merged into
    stdout so an import crash surfaces in the handshake line instead of
    blocking the port read forever.
    """
    if _has_sys("_nova_test_openai_llm_port"):
        return
    var sys_mod = Python.import_module("sys")
    var sub = Python.import_module("subprocess")
    var args = Python.list()
    args.append(sys_mod.executable)
    args.append(PythonObject("tests/openai_mock_server.py"))
    args.append(PythonObject("0"))
    args.append(PythonObject("direct"))
    args.append(PythonObject("--require-key"))
    args.append(PythonObject("test-key"))
    var proc = sub.Popen(
        args,
        stdout=sub.PIPE,
        stderr=sub.STDOUT,
        universal_newlines=PythonObject(True),
    )
    var line = proc.stdout.readline()
    var port_text: String = String(String(line).strip())
    var is_digit = Int(
        py=Python.evaluate("lambda s: int(s.isdigit())")(
            PythonObject(port_text)
        )
    )
    if is_digit != 1:
        raise Error("mock server handshake failed: '" + port_text + "'")
    _set_sys("_nova_test_openai_llm_port", PythonObject(port_text))
    _set_sys("_nova_test_openai_llm_proc", proc)


def _stop_mock_server() raises:
    if _has_sys("_nova_test_openai_llm_proc"):
        var proc = _get_sys("_nova_test_openai_llm_proc")
        Python.evaluate("lambda p: p.terminate()")(proc)


def _mock_port() raises -> Int:
    var port = _get_sys("_nova_test_openai_llm_port")
    return Int(py=Python.int(port))


def _base() raises -> String:
    return "http://127.0.0.1:" + String(_mock_port()) + "/v1"


def _new_provider() raises -> OpenAIProvider:
    return OpenAIProvider(
        api_key="test-key", base_url=_base(), timeout_ms=10_000
    )


def _bytes_to_string(bytes: List[UInt8]) raises -> String:
    var out = String(capacity_bytes=len(bytes) + 1)
    for i in range(len(bytes)):
        out += chr(Int(bytes[i]))
    return out^


# ══════════════════════════════════════════════════════════════════════════════
# Unit tests — payload mapping
# ══════════════════════════════════════════════════════════════════════════════


def test_payload_mapping() raises:
    """System stays in messages; tool carries tool_call_id; name kept."""
    var msgs = List[Message]()
    msgs.append(Message.system("You are a translator"))
    msgs.append(Message.user("Hello"))
    msgs.append(Message.assistant("你好"))
    msgs.append(Message(role="tool", content="42", tool_call_id="call_1"))
    var req = ChatRequest(
        model="",
        messages=msgs,
        temperature=0.5,
        max_tokens=256,
        stream=False,
    )
    var body = OpenAIProvider.build_payload(req, "gpt-4o", False)
    var val = loads(body)
    assert_true(val["model"].string_value() == "gpt-4o", "default model")
    assert_true(Int(val["max_tokens"].int_value()) == 256, "max_tokens")
    assert_true(not val["stream"].bool_value(), "stream false")

    var messages = val["messages"]
    assert_true(
        messages.array_count() == 4, "all 4 messages kept (system included)"
    )
    var m0 = messages[0]
    assert_true(m0["role"].string_value() == "system", "system role stays")
    assert_true(
        m0["content"].string_value() == "You are a translator",
        "system content",
    )
    var m3 = messages[3]
    assert_true(m3["role"].string_value() == "tool", "tool role kept")
    assert_true(
        m3["tool_call_id"].string_value() == "call_1", "tool_call_id present"
    )


def test_payload_name() raises:
    """Message name is preserved on the wire."""
    var msgs = List[Message]()
    msgs.append(Message(role="user", content="Hi", name="Alice"))
    var req = ChatRequest(model="m", messages=msgs, stream=False)
    var body = OpenAIProvider.build_payload(req, "m", False)
    var val = loads(body)
    var m0 = val["messages"][0]
    assert_true(m0["name"].string_value() == "Alice", "name preserved")


def test_payload_tool_calls() raises:
    """Assistant tool_calls JSON passes through verbatim."""
    var msgs = List[Message]()
    msgs.append(
        Message(
            role="assistant",
            content="",
            tool_calls=(
                '[{"id":"call_1","type":"function",'
                '"function":{"name":"add","arguments":"{\\"a\\":1}"}}]'
            ),
        )
    )
    var req = ChatRequest(model="m", messages=msgs, stream=False)
    var body = OpenAIProvider.build_payload(req, "m", False)
    var val = loads(body)
    var m0 = val["messages"][0]
    var tc = m0["tool_calls"]
    assert_true(tc.is_array() and tc.array_count() == 1, "tool_calls array")
    var tc0 = tc[0]
    assert_true(tc0["id"].string_value() == "call_1", "tool call id")
    assert_true(
        tc0["function"]["name"].string_value() == "add", "tool call name"
    )


def test_payload_escaping() raises:
    """JSON-special characters round-trip through build_payload."""
    var msgs = List[Message]()
    msgs.append(Message.user('He said "hi"\nNext line\\back\tend'))
    var req = ChatRequest(model="m", messages=msgs, stream=False)
    var body = OpenAIProvider.build_payload(req, "m", False)
    assert_true(body.find('He said "hi"') < 0, "quote escaped on wire")
    var val = loads(body)
    var content = val["messages"][0]["content"].string_value()
    assert_true(content == 'He said "hi"\nNext line\\back\tend', "round-trip")


def test_payload_tools() raises:
    """A non-empty ``tools`` field is serialized as the function schema."""
    var msgs = List[Message]()
    msgs.append(Message.user("What is 1 + 2?"))
    var req = ChatRequest(
        model="m",
        messages=msgs,
        stream=False,
        tools=(
            '[{"type":"function","function":{"name":"add",'
            '"parameters":{"type":"object","properties":{"a":'
            '{"type":"number"},"b":{"type":"number"}},'
            '"required":["a","b"]}}}]'
        ),
    )
    var body = OpenAIProvider.build_payload(req, "m", False)
    var val = loads(body)
    assert_true(_object_has(val, "tools"), "tools key present")
    var tools = val["tools"]
    assert_true(tools.is_array() and tools.array_count() == 1, "one tool")
    var fn_obj = tools[0]["function"]
    assert_true(fn_obj["name"].string_value() == "add", "tool name")
    assert_true(
        fn_obj["parameters"]["required"].array_count() == 2,
        "tool parameters kept",
    )

    var blank = ChatRequest(model="m", messages=msgs, stream=False)
    var body2 = OpenAIProvider.build_payload(blank, "m", False)
    var val2 = loads(body2)
    assert_true(not _object_has(val2, "tools"), "blank tools omitted")


# ══════════════════════════════════════════════════════════════════════════════
# Unit tests — response parsing
# ══════════════════════════════════════════════════════════════════════════════


def test_from_openai_json_basic() raises:
    """Content, model, finish reason and usage are mapped."""
    var val = loads(
        '{"id":"chatcmpl-1","model":"gpt-4o",'
        '"choices":[{"index":0,'
        '"message":{"role":"assistant","content":"Hello!"},'
        '"finish_reason":"stop"}],'
        '"usage":{"prompt_tokens":10,"completion_tokens":5}}'
    )
    var resp = ChatResponse.from_openai_json(val)
    assert_true(resp.content == "Hello!", "content")
    assert_true(resp.model == "gpt-4o", "model")
    assert_true(resp.finish_reason == "stop", "finish_reason")
    assert_true(resp.prompt_tokens == 10, "prompt_tokens")
    assert_true(resp.completion_tokens == 5, "completion_tokens")


def test_from_openai_json_null_content() raises:
    """A null content (tool-calling model) maps to an empty string."""
    var val = loads(
        '{"model":"m","choices":[{"index":0,'
        '"message":{"role":"assistant","content":null},'
        '"finish_reason":"tool_calls"}]}'
    )
    var resp = ChatResponse.from_openai_json(val)
    assert_true(resp.content == "", "null content -> empty")
    assert_true(resp.finish_reason == "tool_calls", "finish_reason kept")


def test_from_openai_json_no_usage() raises:
    """Missing usage yields zero token counts."""
    var val = loads(
        '{"model":"m","choices":[{"index":0,'
        '"message":{"role":"assistant","content":"ok"},'
        '"finish_reason":"length"}]}'
    )
    var resp = ChatResponse.from_openai_json(val)
    assert_true(resp.finish_reason == "length", "length kept")
    assert_true(resp.prompt_tokens == 0, "no usage -> 0")


def test_from_openai_json_tool_calls() raises:
    """Assistant tool_calls serialize into the response field."""
    var val = loads(
        '{"model":"m","choices":[{"index":0,"message":'
        '{"role":"assistant","content":null,"tool_calls":['
        '{"id":"call_1","type":"function","function":'
        '{"name":"add","arguments":"{\\"a\\":1,\\"b\\":2}"}}]},'
        '"finish_reason":"tool_calls"}]}'
    )
    var resp = ChatResponse.from_openai_json(val)
    assert_true(resp.finish_reason == "tool_calls", "finish_reason kept")
    assert_true(resp.tool_calls.find('"name":"add"') >= 0, "tool name in json")
    assert_true(resp.tool_calls.find('"id":"call_1"') >= 0, "tool id in json")


# ══════════════════════════════════════════════════════════════════════════════
# Unit tests — SSE frame parsing
# ══════════════════════════════════════════════════════════════════════════════


def test_sse_content_delta() raises:
    """A content delta yields a content chunk."""
    var parsed = StreamChunk.from_openai_sse(
        '{"id":"1","object":"chat.completion.chunk","model":"m",'
        '"choices":[{"index":0,"delta":{"content":"Hello"},'
        '"finish_reason":null}]}'
    )
    assert_true(parsed is not None, "delta parses")
    var c = parsed.value().copy()
    assert_true(c.content == "Hello", "delta content")
    assert_true(c.finish_reason == "", "no finish yet")


def test_sse_finish_frame() raises:
    """The final frame carries the finish reason with empty content."""
    var parsed = StreamChunk.from_openai_sse(
        '{"id":"1","object":"chat.completion.chunk","model":"m",'
        '"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}'
    )
    assert_true(parsed is not None, "finish frame parses")
    var c = parsed.value().copy()
    assert_true(c.content == "", "no content")
    assert_true(c.finish_reason == "stop", "finish reason")


def test_sse_done_sentinel() raises:
    """The [DONE] sentinel yields None."""
    var parsed = StreamChunk.from_openai_sse("[DONE]")
    assert_true(parsed is None, "DONE ignored")


def test_sse_no_content_no_finish() raises:
    """A frame with neither content nor finish (role announcement) -> None."""
    var parsed = StreamChunk.from_openai_sse(
        '{"id":"1","object":"chat.completion.chunk","model":"m",'
        '"choices":[{"index":0,"delta":{"role":"assistant"},'
        '"finish_reason":null}]}'
    )
    assert_true(parsed is None, "role announcement ignored")


def test_sse_invalid_json() raises:
    """Non-JSON data is tolerated (returns None)."""
    var parsed = StreamChunk.from_openai_sse("not json at all")
    assert_true(parsed is None, "invalid json -> None")


def test_sse_tool_calls_delta() raises:
    """A tool_calls fragment frame yields a chunk carrying the delta."""
    var parsed = StreamChunk.from_openai_sse(
        '{"id":"1","object":"chat.completion.chunk","model":"m",'
        '"choices":[{"index":0,'
        '"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function"}]},'
        '"finish_reason":null}]}'
    )
    assert_true(parsed is not None, "tool_calls frame parses")
    var c = parsed.value().copy()
    assert_true(c.content == "", "no content delta")
    assert_true(c.tool_calls_delta.find('"id":"call_1"') >= 0, "fragment kept")


def test_parse_openai_sse_accumulates_tool_calls() raises:
    """Split tool_calls fragments reassemble on the final chunk.

    OpenAI streams the tool call as separate frames (id/type, name,
    then arguments in pieces).  ``_parse_openai_sse`` must merge them
    across the stream and attach the complete array to the final chunk.
    """
    var sse = (
        'data: {"id":"1","choices":[{"index":0,'
        '"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function"}]},'
        '"finish_reason":null}]}\n\n'
        'data: {"id":"1","choices":[{"index":0,'
        '"delta":{"tool_calls":[{"index":0,"function":{"name":"add"}}]},'
        '"finish_reason":null}]}\n\n'
        'data: {"id":"1","choices":[{"index":0,'
        '"delta":{"tool_calls":[{"index":0,'
        '"function":{"arguments":"{\\"a\\": 1"}}]},'
        '"finish_reason":null}]}\n\n'
        'data: {"id":"1","choices":[{"index":0,'
        '"delta":{"tool_calls":[{"index":0,'
        '"function":{"arguments":", \\"b\\": 2}"}}]},'
        '"finish_reason":null}]}\n\n'
        'data: {"id":"1","choices":[{"index":0,"delta":{},'
        '"finish_reason":"tool_calls"}]}\n\n'
        "data: [DONE]\n\n"
    )
    var chunks = _parse_openai_sse(sse)
    assert_true(len(chunks) == 5, "four fragments + finish frame")
    var last = chunks[len(chunks) - 1].copy()
    assert_true(last.finish_reason == "tool_calls", "final finish reason")
    assert_true(last.tool_calls_json.find('"name":"add"') >= 0, "name merged")
    assert_true(
        last.tool_calls_json.find('"arguments":"{\\"a\\": 1, \\"b\\": 2}"')
        >= 0,
        "arguments concatenated",
    )
    # Content chunks stay empty — a pure tool-call stream has no text.
    assert_true(chunks[0].content == "", "no text on tool frames")


def test_usage_extract_and_wire_edges() raises:
    """Anthropic usage extraction and the terminal usage wire frame.

    _extract_anthropic_usage answers present=False for every event
    except message_start (embedded message model + input_tokens) and
    a message_delta that actually carries usage; the wire guard
    returns None only when model, prompt and completion are ALL
    empty — flipping any single arm would swallow a real trailer.
    """
    var none1 = _extract_anthropic_usage(
        "content_block_delta",
        '{"delta":{"type":"text_delta","text":"x"}}',
    )
    assert_true(not none1.present, "content frames carry no usage")

    var start = _extract_anthropic_usage(
        "message_start",
        '{"message":{"model":"claude-x","usage":{"input_tokens":11}}}',
    )
    assert_true(start.present, "message_start always counts")
    assert_true(start.model == "claude-x", "the embedded model")
    assert_true(start.prompt == 11, "input_tokens from the message")
    assert_true(start.completion == 0, "no output tokens yet")

    var bare_delta = _extract_anthropic_usage(
        "message_delta",
        '{"delta":{"stop_reason":"end_turn"}}',
    )
    assert_true(
        not bare_delta.present,
        "a delta without usage is skipped, not counted as zero",
    )

    var with_usage = _extract_anthropic_usage(
        "message_delta",
        '{"usage":{"output_tokens":7}}',
    )
    assert_true(with_usage.present, "a delta with usage counts")
    assert_true(with_usage.completion == 7, "output_tokens")

    # the wire guard: all-empty yields None; any single member alone
    # still emits a frame
    assert_true(_usage_wire("", 0, 0) is None, "all-empty: no trailer")
    var w1 = _usage_wire("m", 0, 0)
    assert_true(w1 is not None, "a model alone emits the frame")
    var w2 = _usage_wire("", 10, 0)
    assert_true(w2 is not None, "prompt alone emits the frame")
    var w3 = _usage_wire("", 0, 5)
    assert_true(w3 is not None, "completion alone emits the frame")

    assert_true(_anthropic_delta_text("") == "", "an empty payload")


def test_parse_anthropic_sse_frames() raises:
    """Anthropic frames: delta events, ping suppression, CRLF, flush.

    Only ``_parse_openai_sse`` was pinned; the Anthropic parser ran
    solely through live/e2e paths.  The frame walk has real decisions:
    CRLF endings must not leave a ``\r`` inside the JSON, non-content
    events (``message_start``, ``ping``) yield nothing, a multi-line
    ``data:`` body rejoins with newlines, and a stream that ends
    without a final blank line must still flush its last frame.
    """
    var sse = (
        "event: message_start\n\n"
        'event: ping\r\ndata: {"type":"ping"}\r\n\r\n'
        "event: content_block_delta\n"
        'data: {"delta":{"type":"text_delta","text":"Hel"}}\n\n'
        "event: content_block_delta\r\n"
        'data: {"delta":{"type":"text_delta","text":"lo"}}\r\n\r\n'
        "event: content_block_delta\n"
        'data: {"delta":{"type":"text_delta",\n'
        'data: "text":"multi"}}\n\n'
        "event: message_delta\n"
        'data: {"delta":{"stop_reason":"end_turn"}}\n\n'
        "event: content_block_delta\n"
        'data: {"delta":{"type":"text_delta","text":"!"}}'
    )
    var chunks = _parse_anthropic_sse(sse)
    assert_true(
        len(chunks) == 5,
        "three deltas + finish + trailing flush = 5, got "
        + String(len(chunks)),
    )
    assert_true(chunks[0].content == "Hel", "first delta, LF frames")
    assert_true(chunks[1].content == "lo", "second delta, CRLF frames cleaned")
    assert_true(chunks[2].content == "multi", "a multi-line data body rejoins")
    assert_true(
        chunks[3].finish_reason == "stop",
        "end_turn maps to the neutral finish reason, got "
        + chunks[3].finish_reason,
    )
    assert_true(
        chunks[4].content == "!" and chunks[4].finish_reason == "",
        "a stream ending without a blank line still flushes its last frame",
    )


# ══════════════════════════════════════════════════════════════════════════════
# End-to-end tests (mock server)
# ══════════════════════════════════════════════════════════════════════════════


def test_chat_non_stream() raises:
    """Non-streaming chat round-trips through the mock server."""
    var provider = _new_provider()
    var msgs = List[Message]()
    msgs.append(Message.user("Who are you?"))
    var resp = provider.chat(
        ChatRequest(model="gpt-4o", messages=msgs, stream=False)
    )
    assert_true(resp.content == "Hello, Nova agent!", "mock direct content")
    assert_true(resp.model == "gpt-4o", "model echoed")
    assert_true(resp.finish_reason == "stop", "finish_reason")
    assert_true(resp.prompt_tokens == 12, "usage prompt_tokens")
    assert_true(resp.completion_tokens == 6, "usage completion_tokens")


def test_chat_stream() raises:
    """Streaming chat collects text deltas plus the stop chunk."""
    var provider = _new_provider()
    var msgs = List[Message]()
    msgs.append(Message.user("Hi there"))
    var chunks = provider.chat_stream(
        ChatRequest(model="gpt-4o", messages=msgs)
    )
    assert_true(len(chunks) >= 2, "deltas + final stop chunk")
    var joined = ""
    for i in range(len(chunks)):
        joined += chunks[i].content
    assert_true(joined == "Hello from streaming mock!", "joined deltas")
    assert_true(chunks[len(chunks) - 1].finish_reason == "stop", "final stop")


def test_chat_to_sse() raises:
    """Chat_to_sse returns a closed channel with SSE data frames."""
    var provider = _new_provider()
    var msgs = List[Message]()
    msgs.append(Message.user("Hi"))
    var ch = provider.chat_to_sse(ChatRequest(model="gpt-4o", messages=msgs))
    assert_true(ch.is_closed(), "channel closed")
    assert_true(ch.pending() > 0, "buffered events")

    var cancel = Cancel.never()
    var first = ch.next(cancel)
    assert_true(first is not None, "first frame bytes present")
    var text = _bytes_to_string(first.value().copy())
    assert_true(text.startswith("data: "), "sse data frame")


def test_bad_api_key() raises:
    """A wrong Bearer key surfaces as an Error from chat()."""
    var provider = OpenAIProvider(
        api_key="wrong-key", base_url=_base(), timeout_ms=10_000
    )
    var msgs = List[Message]()
    msgs.append(Message.user("Hi"))
    var failed = False
    try:
        _ = provider.chat(ChatRequest(model="m", messages=msgs, stream=False))
    except:
        failed = True
    assert_true(failed, "bad api key raises Error")


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def test_chat_to_sse_stream_glue() raises:
    """The OpenAI twin of the Anthropic SSE-response glue.

    Same three proxy headers and the https/clear routing — never
    witnessed: the source beneath is pinned, the transport renders
    headers in e2e, but this glue (the seam every streamed LLM
    response crosses) had no test of its own.
    """
    var provider = _new_provider()
    var msgs = List[Message]()
    msgs.append(Message.user("Hi"))
    var resp = provider.chat_to_sse_stream(
        ChatRequest(model="mock-gpt", messages=msgs)
    )
    assert_true(
        String(resp.headers.get("Content-Type")).find("text/event-stream") >= 0,
        "the SSE content type is set",
    )
    assert_true(
        String(resp.headers.get("Cache-Control")) == "no-cache",
        "no-cache for proxy caches",
    )
    assert_true(
        String(resp.headers.get("X-Accel-Buffering")) == "no",
        "nginx buffering disabled: "
        + String(resp.headers.get("X-Accel-Buffering")),
    )

    var out = String()
    var src = resp.body_stream.take()
    var cancel = Cancel.never()
    while True:
        var maybe = src.next(cancel)
        if not maybe:
            break
        var chunk = maybe.value().copy()
        for i in range(len(chunk)):
            out += chr(Int(chunk[i]))
    # the source re-frames each delta separately (the mock splits
    # STREAM_TEXT mid-text), so both halves arrive as their own event
    assert_true(
        out.find('"content":"Hello from st') >= 0
        and out.find('"content":"reaming mock!"') >= 0,
        "both streamed deltas cross the glue: " + out,
    )
    # the re-framing contract (docstring): every chat.completion.chunk
    # becomes a compact content event; frames WITHOUT content — the
    # finish chunk, the [DONE] sentinel — are skipped, not forwarded
    assert_true(
        out.find("finish_reason") == -1 and out.find("[DONE]") == -1,
        "contentless frames are skipped: " + out,
    )
    print("[OK] test_chat_to_sse_stream_glue")


def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_payload_mapping")
    tests.append("test_payload_name")
    tests.append("test_payload_tool_calls")
    tests.append("test_payload_escaping")
    tests.append("test_payload_tools")
    tests.append("test_from_openai_json_basic")
    tests.append("test_from_openai_json_tool_calls")
    tests.append("test_from_openai_json_null_content")
    tests.append("test_from_openai_json_no_usage")
    tests.append("test_chat_to_sse_stream_glue")
    tests.append("test_sse_content_delta")
    tests.append("test_sse_finish_frame")
    tests.append("test_sse_done_sentinel")
    tests.append("test_sse_no_content_no_finish")
    tests.append("test_sse_invalid_json")
    tests.append("test_sse_tool_calls_delta")
    tests.append("test_parse_openai_sse_accumulates_tool_calls")
    tests.append("test_parse_anthropic_sse_frames")
    tests.append("test_usage_extract_and_wire_edges")

    # End-to-end tests need the mock server.
    _start_mock_server()
    tests.append("test_chat_non_stream")
    tests.append("test_chat_stream")
    tests.append("test_chat_to_sse")
    tests.append("test_bad_api_key")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_payload_mapping":
                test_payload_mapping()
            if name == "test_payload_name":
                test_payload_name()
            if name == "test_payload_tool_calls":
                test_payload_tool_calls()
            if name == "test_payload_escaping":
                test_payload_escaping()
            if name == "test_payload_tools":
                test_payload_tools()
            if name == "test_from_openai_json_basic":
                test_from_openai_json_basic()
            if name == "test_from_openai_json_tool_calls":
                test_from_openai_json_tool_calls()
            if name == "test_from_openai_json_null_content":
                test_from_openai_json_null_content()
            if name == "test_from_openai_json_no_usage":
                test_from_openai_json_no_usage()
            if name == "test_chat_to_sse_stream_glue":
                test_chat_to_sse_stream_glue()
            if name == "test_sse_content_delta":
                test_sse_content_delta()
            if name == "test_sse_finish_frame":
                test_sse_finish_frame()
            if name == "test_sse_done_sentinel":
                test_sse_done_sentinel()
            if name == "test_sse_no_content_no_finish":
                test_sse_no_content_no_finish()
            if name == "test_sse_invalid_json":
                test_sse_invalid_json()
            if name == "test_sse_tool_calls_delta":
                test_sse_tool_calls_delta()
            if name == "test_parse_openai_sse_accumulates_tool_calls":
                test_parse_openai_sse_accumulates_tool_calls()
            if name == "test_parse_anthropic_sse_frames":
                test_parse_anthropic_sse_frames()
            if name == "test_usage_extract_and_wire_edges":
                test_usage_extract_and_wire_edges()
            if name == "test_chat_non_stream":
                test_chat_non_stream()
            if name == "test_chat_stream":
                test_chat_stream()
            if name == "test_chat_to_sse":
                test_chat_to_sse()
            if name == "test_bad_api_key":
                test_bad_api_key()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    _stop_mock_server()

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
