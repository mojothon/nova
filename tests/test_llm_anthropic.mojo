"""Tests for the Anthropic LLM provider (native HTTP — no Python SDK).

Two layers:

1. Unit tests (no network): Anthropic message-format mapping
   (``build_payload``), response parsing (``ChatResponse.from_anthropic``)
   and SSE frame parsing (``StreamChunk.from_anthropic_sse``).
2. End-to-end tests: spawns ``tests/anthropic_mock_server.py`` and drives
   a real ``AnthropicProvider`` over HTTP — non-streaming chat, streaming
   chat, SSE channel output, and auth failure (bad ``x-api-key``).

Run: mojo run -I src tests/test_llm_anthropic.mojo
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
    AnthropicProvider,
)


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
    return Python.evaluate("lambda s, k: s.__getattribute__(k)")(sys, PythonObject(key))


def _has_sys(key: String) raises -> Bool:
    var sys = Python.import_module("sys")
    var has = Python.evaluate("lambda s, k: int(hasattr(s, k))")(sys, PythonObject(key))
    return Int(py=has) == 1


def _start_mock_server() raises:
    """Spawn anthropic_mock_server.py and record its port in sys.

    Uses ``sys.executable`` (the interpreter Mojo's Python interop is
    already running on) instead of a bare ``python`` so the spawn works
    even when the test binary runs outside the pixi environment where
    ``python`` may not be on PATH.  Child stderr is merged into stdout so
    an import crash surfaces in the handshake line instead of blocking
    the port read forever.
    """
    if _has_sys("_nova_test_anthropic_port"):
        return
    var sys_mod = Python.import_module("sys")
    var sub = Python.import_module("subprocess")
    var args = Python.list()
    args.append(sys_mod.executable)
    args.append(PythonObject("tests/anthropic_mock_server.py"))
    args.append(PythonObject("0"))
    var proc = sub.Popen(
        args,
        stdout=sub.PIPE,
        stderr=sub.STDOUT,
        universal_newlines=PythonObject(True),
    )
    var line = proc.stdout.readline()
    var port_text: String = String(String(line).strip())
    var is_digit = Int(
        py=Python.evaluate("lambda s: int(s.isdigit())")(PythonObject(port_text))
    )
    if is_digit != 1:
        raise Error("mock server handshake failed: '" + port_text + "'")
    _set_sys("_nova_test_anthropic_port", PythonObject(port_text))
    _set_sys("_nova_test_anthropic_proc", proc)


def _stop_mock_server() raises:
    if _has_sys("_nova_test_anthropic_proc"):
        var proc = _get_sys("_nova_test_anthropic_proc")
        Python.evaluate("lambda p: p.terminate()")(proc)


def _mock_port() raises -> Int:
    var port = _get_sys("_nova_test_anthropic_port")
    return Int(py=Python.int(port))


def _base() raises -> String:
    return "http://127.0.0.1:" + String(_mock_port())


def _new_provider() raises -> AnthropicProvider:
    return AnthropicProvider(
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
    """System hoisted, tool folded into user, defaults applied."""
    var msgs = List[Message]()
    msgs.append(Message.system("You are a translator"))
    msgs.append(Message.user("Hello"))
    msgs.append(Message.assistant("你好"))
    msgs.append(Message(role="tool", content="42", tool_call_id="call_1"))
    var req = ChatRequest(
        model="", messages=msgs, temperature=0.5, max_tokens=256, stream=False,
    )
    var body = AnthropicProvider.build_payload(req, "claude-sonnet-4", False)
    var val = loads(body)
    assert_true(
        val["system"].string_value() == "You are a translator",
        "system hoisted to top level",
    )
    assert_true(val["model"].string_value() == "claude-sonnet-4", "default model")
    assert_true(Int(val["max_tokens"].int_value()) == 256, "max_tokens")
    assert_true(not val["stream"].bool_value(), "stream false")

    var messages = val["messages"]
    assert_true(messages.array_count() == 3, "3 non-system messages")
    var m0 = messages[0]
    assert_true(m0["role"].string_value() == "user", "first role user")
    assert_true(m0["content"].string_value() == "Hello", "first content")
    var m2 = messages[2]
    assert_true(m2["role"].string_value() == "user", "tool mapped to user")
    assert_true(
        m2["content"].string_value().startswith("[tool_result call_1]"),
        "tool result prefixed",
    )


def test_payload_multiple_systems() raises:
    """Multiple system messages join with a blank line."""
    var msgs = List[Message]()
    msgs.append(Message.system("First"))
    msgs.append(Message.system("Second"))
    msgs.append(Message.user("Hi"))
    var req = ChatRequest(model="m", messages=msgs, stream=False)
    var body = AnthropicProvider.build_payload(req, "m", False)
    var val = loads(body)
    assert_true(
        val["system"].string_value() == "First\n\nSecond", "joined system"
    )
    assert_true(val["messages"].array_count() == 1, "only user in messages")


def test_payload_escaping() raises:
    """JSON-special characters round-trip through build_payload."""
    var msgs = List[Message]()
    msgs.append(Message.user('He said "hi"\nNext line\\back\tend'))
    var req = ChatRequest(model="m", messages=msgs, stream=False)
    var body = AnthropicProvider.build_payload(req, "m", False)
    # Escaped wire text must not contain the raw quote inside content.
    assert_true(body.find('He said "hi"') < 0, "quote escaped on wire")
    # And the payload parses back to the identical content.
    var val = loads(body)
    var content = val["messages"][0]["content"].string_value()
    assert_true(content == 'He said "hi"\nNext line\\back\tend', "round-trip")


# ══════════════════════════════════════════════════════════════════════════════
# Unit tests — response parsing
# ══════════════════════════════════════════════════════════════════════════════


def test_from_anthropic_join_text() raises:
    """Text blocks joined; tool_use blocks skipped; usage mapped."""
    var val = loads(
        '{"id":"msg_1","type":"message","role":"assistant",'
        '"model":"claude-sonnet-4",'
        '"content":[{"type":"text","text":"Hello "},'
        '{"type":"text","text":"world"},'
        '{"type":"tool_use","name":"x","input":{}}],'
        '"stop_reason":"end_turn",'
        '"usage":{"input_tokens":11,"output_tokens":7}}'
    )
    var resp = ChatResponse.from_anthropic(val)
    assert_true(resp.content == "Hello world", "joined text blocks")
    assert_true(resp.model == "claude-sonnet-4", "model")
    assert_true(resp.finish_reason == "stop", "end_turn -> stop")
    assert_true(resp.prompt_tokens == 11, "input_tokens")
    assert_true(resp.completion_tokens == 7, "output_tokens")


def test_from_anthropic_stop_reasons() raises:
    """Max_tokens / tool_use map to the neutral finish reasons."""
    var val = loads(
        '{"content":[{"type":"text","text":"hi"}],"stop_reason":"max_tokens"}'
    )
    var resp = ChatResponse.from_anthropic(val)
    assert_true(resp.finish_reason == "length", "max_tokens -> length")

    # No stop_reason field: the default "stop" stands (auto-str pin).
    var vald = loads('{"content":[{"type":"text","text":"plain"}]}')
    var respd = ChatResponse.from_anthropic(vald)
    assert_true(respd.finish_reason == "stop", "default stop: " + respd.finish_reason)

    var val2 = loads(
        '{"content":[{"type":"text","text":""}],"stop_reason":"tool_use"}'
    )
    var resp2 = ChatResponse.from_anthropic(val2)
    assert_true(resp2.finish_reason == "tool_calls", "tool_use -> tool_calls")

    var val3 = loads(
        '{"content":[{"type":"text","text":"x"}],'
        '"stop_reason":"stop_sequence"}'
    )
    var resp3 = ChatResponse.from_anthropic(val3)
    assert_true(resp3.finish_reason == "stop", "stop_sequence -> stop")


def test_from_anthropic_empty_content() raises:
    """No content array / no usage are tolerated."""
    var val = loads('{"model":"m","stop_reason":"end_turn"}')
    var resp = ChatResponse.from_anthropic(val)
    assert_true(resp.content == "", "empty content")
    assert_true(resp.prompt_tokens == 0, "no usage -> 0")


def test_from_anthropic_tool_use_and_string_content() raises:
    """The tool_use normalization, string content, and partial-parse keep paths.

    ``from_anthropic`` was pinned for text joins and stop mapping —
    but the ``tool_use`` -> neutral-JSON normalization, the plain-
    string ``content`` branch, and the mid-stream structural failure
    that must KEEP accumulated text were never asserted.
    """
    # 1. a tool_use block normalizes into the OpenAI-compatible array
    var val = loads(
        '{"content":[{"type":"text","text":"calling"},'
        '{"type":"tool_use","id":"tu_1","name":"add",'
        '"input":{"a":1,"b":2}}],"stop_reason":"tool_use"}'
    )
    var resp = ChatResponse.from_anthropic(val)
    assert_true(resp.finish_reason == "tool_calls", "tool_use stop maps")
    assert_true(
        resp.tool_calls
        == '[{"id":"tu_1","type":"function","function":{"name":"add",'
        + '"arguments":"{\\"a\\":1,\\"b\\":2}"}}]',
        "the exact neutral shape: " + resp.tool_calls,
    )

    # 2. a plain-string content is accepted verbatim
    var val2 = loads(
        '{"content":"plain answer","model":"m","stop_reason":"refusal"}'
    )
    var resp2 = ChatResponse.from_anthropic(val2)
    assert_true(resp2.content == "plain answer", "string content taken verbatim")
    assert_true(resp2.finish_reason == "refusal", "refusal passes through")

    # 3. a structurally unexpected block keeps the text accumulated so far
    var val3 = loads(
        '{"content":[{"type":"text","text":"kept "},'
        '{"text":"dropped"}],"stop_reason":"end_turn"}'
    )
    var resp3 = ChatResponse.from_anthropic(val3)
    assert_true(
        resp3.content == "kept ",
        "a mid-array failure keeps the text parsed so far, got "
        + resp3.content,
    )


# ══════════════════════════════════════════════════════════════════════════════
# Unit tests — SSE frame parsing
# ══════════════════════════════════════════════════════════════════════════════


def test_sse_content_delta() raises:
    """Content_block_delta text_delta yields a content chunk."""
    var val = loads(
        '{"type":"content_block_delta","index":0,'
        '"delta":{"type":"text_delta","text":"Hello"}}'
    )
    var parsed = StreamChunk.from_anthropic_sse("content_block_delta", val)
    assert_true(parsed is not None, "delta parses")
    var c = parsed.value().copy()
    assert_true(c.content == "Hello", "delta text")
    assert_true(c.finish_reason == "", "no finish yet")


def test_sse_message_delta() raises:
    """Message_delta carries the mapped stop reason."""
    var val = loads(
        '{"type":"message_delta","delta":{"stop_reason":"end_turn"},'
        '"usage":{"output_tokens":7}}'
    )
    var parsed = StreamChunk.from_anthropic_sse("message_delta", val)
    assert_true(parsed is not None, "message_delta parses")
    var c = parsed.value().copy()
    assert_true(c.content == "", "no content")
    assert_true(c.finish_reason == "stop", "end_turn -> stop")

    var val2 = loads(
        '{"type":"message_delta","delta":{"stop_reason":"max_tokens"}}'
    )
    var parsed2 = StreamChunk.from_anthropic_sse("message_delta", val2)
    assert_true(parsed2 is not None, "second parses")
    var c2 = parsed2.value().copy()
    assert_true(c2.finish_reason == "length", "max_tokens -> length")


def test_sse_ignored_frames() raises:
    """Ping / message_start / content_block_start yield None."""
    var ping = loads('{"type":"ping"}')
    var parsed = StreamChunk.from_anthropic_sse("ping", ping)
    assert_true(parsed is None, "ping ignored")

    var start = loads('{"type":"message_start","message":{"id":"m"}}')
    var parsed2 = StreamChunk.from_anthropic_sse("message_start", start)
    assert_true(parsed2 is None, "message_start ignored")

    var block = loads(
        '{"type":"content_block_start","index":0,'
        '"content_block":{"type":"text","text":""}}'
    )
    var parsed3 = StreamChunk.from_anthropic_sse("content_block_start", block)
    assert_true(parsed3 is None, "content_block_start ignored")


# ══════════════════════════════════════════════════════════════════════════════
# End-to-end tests (mock server)
# ══════════════════════════════════════════════════════════════════════════════


def test_chat_non_stream() raises:
    """Non-streaming chat round-trips through the mock server."""
    var provider = _new_provider()
    var msgs = List[Message]()
    msgs.append(Message.user("Who are you?"))
    var resp = provider.chat(
        ChatRequest(model="claude-sonnet-4", messages=msgs, stream=False)
    )
    assert_true(resp.content.startswith("Echo:"), "mock echo content")
    assert_true(resp.model == "claude-sonnet-4", "model echoed")
    assert_true(resp.finish_reason == "stop", "end_turn -> stop")
    assert_true(resp.prompt_tokens == 11, "usage input_tokens")
    assert_true(resp.completion_tokens == 12, "usage output_tokens")


def test_chat_stream() raises:
    """Streaming chat collects text deltas plus the stop chunk."""
    var provider = _new_provider()
    var msgs = List[Message]()
    msgs.append(Message.user("Hi there"))
    var chunks = provider.chat_stream(
        ChatRequest(model="claude-sonnet-4", messages=msgs)
    )
    assert_true(len(chunks) >= 2, "deltas + final stop chunk")
    var joined = ""
    for i in range(len(chunks)):
        joined += chunks[i].content
    assert_true(joined.startswith("Echo:"), "joined deltas")
    assert_true(chunks[len(chunks) - 1].finish_reason == "stop", "final stop")


def test_stream_source_crlf_and_trailing_flush() raises:
    """OpenAISseSource framing over a real download: CRLF boundaries,
    frames spanning reads, several frames per read, trailing flush.

    The buffered ``chat_stream`` path parses ``resp.text()`` — it never
    touches ``OpenAISseSource``.  The framer's decisions (LF vs CRLF
    blank lines, reassembly across reads, an unterminated tail) were
    never exercised.  The mock's CRLF-TRAILING route sends CRLF frames
    in small flushed pieces and ends the body with a frame that has no
    trailing blank line.
    """
    var provider = _new_provider()
    var msgs = List[Message]()
    msgs.append(Message.user("CRLF-TRAILING"))
    var src = provider.stream_source_clear(
        ChatRequest(model="claude-sonnet-4", messages=msgs)
    )
    var cancel = Cancel.never()
    var frames = List[String]()
    while True:
        var maybe = src.next(cancel)
        if not maybe:
            break
        frames.append(_bytes_to_string(maybe.value().copy()))
    assert_true(
        len(frames) == 3,
        "three text deltas through the framer, got " + String(len(frames)),
    )
    assert_true(frames[0].find("Hel") >= 0, "frame 1: " + frames[0])
    assert_true(frames[1].find("lo!") >= 0, "frame 2: " + frames[1])
    assert_true(
        frames[2].find("?") >= 0,
        "the unterminated trailing frame is flushed: " + frames[2],
    )


def test_chat_to_sse() raises:
    """Chat_to_sse returns a closed channel with SSE data frames."""
    var provider = _new_provider()
    var msgs = List[Message]()
    msgs.append(Message.user("Hi"))
    var ch = provider.chat_to_sse(
        ChatRequest(model="claude-sonnet-4", messages=msgs)
    )
    assert_true(ch.is_closed(), "channel closed")
    assert_true(ch.pending() > 0, "buffered events")

    var cancel = Cancel.never()
    var first = ch.next(cancel)
    assert_true(first is not None, "first frame bytes present")
    var text = _bytes_to_string(first.value().copy())
    assert_true(text.startswith("data: "), "sse data frame")


def test_bad_api_key() raises:
    """A wrong x-api-key surfaces as an Error from chat()."""
    var provider = AnthropicProvider(
        api_key="wrong-key", base_url=_base(), timeout_ms=10_000
    )
    var msgs = List[Message]()
    msgs.append(Message.user("Hi"))
    var failed = False
    try:
        _ = provider.chat(
            ChatRequest(model="m", messages=msgs, stream=False)
        )
    except:
        failed = True
    assert_true(failed, "bad api key raises Error")


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def test_chat_to_sse_stream_glue() raises:
    """``chat_to_sse_stream`` had no witness (neither provider).

    The source underneath is pinned (``stream_source_clear``
    frames), and e2e asserts ``text/event-stream`` through the
    transport — but the glue between them never ran: the three
    proxy headers and the https/clear routing.  A mutant dropping
    X-Accel-Buffering lets nginx buffer the stream into one blob
    and the typewriter effect dies.
    """
    var provider = _new_provider()
    var msgs = List[Message]()
    msgs.append(Message.user("Hi"))
    var resp = provider.chat_to_sse_stream(
        ChatRequest(model="claude-sonnet-4", messages=msgs)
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
        "nginx buffering disabled: " + String(resp.headers.get("X-Accel-Buffering")),
    )

    # the body carries only the re-framed deltas: every
    # content_block_delta becomes data: {"content": ...}; the
    # non-content frames (message_start, content_block_stop,
    # message_stop) are skipped, not passed through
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
    assert_true(
        out.find('"content":"Echo: Hi"') >= 0,
        "the delta is re-framed as a content event: " + out,
    )
    assert_true(out.find("message_stop") == -1,
        "message_stop is skipped")
    assert_true(out.find("content_block_start") == -1,
        "content_block_start is skipped")
    print("[OK] test_chat_to_sse_stream_glue")

def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_payload_mapping")
    tests.append("test_payload_multiple_systems")
    tests.append("test_payload_escaping")
    tests.append("test_from_anthropic_join_text")
    tests.append("test_from_anthropic_stop_reasons")
    tests.append("test_from_anthropic_empty_content")
    tests.append("test_from_anthropic_tool_use_and_string_content")
    tests.append("test_sse_content_delta")
    tests.append("test_sse_message_delta")
    tests.append("test_sse_ignored_frames")

    # End-to-end tests need the mock server.
    _start_mock_server()
    tests.append("test_chat_non_stream")
    tests.append("test_chat_stream")
    tests.append("test_stream_source_crlf_and_trailing_flush")
    tests.append("test_chat_to_sse")
    tests.append("test_chat_to_sse_stream_glue")
    tests.append("test_bad_api_key")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_payload_mapping":
                test_payload_mapping()
            if name == "test_payload_multiple_systems":
                test_payload_multiple_systems()
            if name == "test_payload_escaping":
                test_payload_escaping()
            if name == "test_from_anthropic_join_text":
                test_from_anthropic_join_text()
            if name == "test_from_anthropic_stop_reasons":
                test_from_anthropic_stop_reasons()
            if name == "test_from_anthropic_empty_content":
                test_from_anthropic_empty_content()
            if name == "test_from_anthropic_tool_use_and_string_content":
                test_from_anthropic_tool_use_and_string_content()
            if name == "test_sse_content_delta":
                test_sse_content_delta()
            if name == "test_sse_message_delta":
                test_sse_message_delta()
            if name == "test_sse_ignored_frames":
                test_sse_ignored_frames()
            if name == "test_chat_non_stream":
                test_chat_non_stream()
            if name == "test_chat_stream":
                test_chat_stream()
            if name == "test_stream_source_crlf_and_trailing_flush":
                test_stream_source_crlf_and_trailing_flush()
            if name == "test_chat_to_sse":
                test_chat_to_sse()
            if name == "test_chat_to_sse_stream_glue":
                test_chat_to_sse_stream_glue()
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
