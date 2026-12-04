"""Unit tests for Nova LLM provider types.

Validates:
- Message construction (system/user/assistant) and to_dict()
- ChatRequest construction and to_dict()
- ChatResponse.from_openai() parsing
- StreamChunk.from_openai_chunk() parsing
- OpenAIProvider construction (native HTTP — no openai package needed)

Note: Provider construction is offline; live API round-trips live in
``tests/test_llm_openai_e2e.mojo`` (mock server) and
``tests/test_llm_anthropic.mojo``.
"""

from std.collections import List
from std.python import Python, PythonObject

from json.prelude import loads

from nova.llm.types import (
    Message, ChatRequest, ChatResponse, StreamChunk,
)
from nova.llm.provider.sse import (
    _extract_openai_usage, _extract_anthropic_usage, _anthropic_delta_text,
)


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def _make_py_dict() raises -> PythonObject:
    """Create an empty Python dict."""
    return Python.dict()


def _make_py_list() raises -> PythonObject:
    """Create an empty Python list."""
    return Python.list()


def _setitem(d: PythonObject, key: String, value: PythonObject) raises:
    """Set a key-value pair on a Python dict."""
    _ = d.__setitem__(key, value=value)


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


# ══════════════════════════════════════════════════════════════════════════════
# Test 1: Message types
# ══════════════════════════════════════════════════════════════════════════════


def test_message_system() raises:
    """Message.system() creates a system message."""
    var msg = Message.system("You are helpful")
    assert_true(msg.role == "system", "role should be system")
    assert_true(msg.content == "You are helpful", "content should match")


def test_message_user() raises:
    """Message.user() creates a user message."""
    var msg = Message.user("Hello")
    assert_true(msg.role == "user", "role should be user")
    assert_true(msg.content == "Hello", "content should match")


def test_message_assistant() raises:
    """Message.assistant() creates an assistant message."""
    var msg = Message.assistant("Hi there")
    assert_true(msg.role == "assistant", "role should be assistant")


def test_message_to_dict() raises:
    """To_dict() produces a Python dict with role+content."""
    var msg = Message.system("Instructions")
    var d = msg.to_dict()
    var role = String(d["role"])
    assert_true(role == "system", "dict role should be system")
    var content = String(d["content"])
    assert_true(content == "Instructions", "dict content should match")
    # tool_calls round-trip: the JSON string is parsed back into a
    # Python object (needs the real json module name).
    var tc = Message(role="assistant", content="",
        tool_calls='[{"id":"c1","type":"function","function":{"name":"add"}}]')
    var dtc = tc.to_dict()
    var tcs = String(dtc["tool_calls"])
    assert_true(tcs.find("'name': 'add'") >= 0 or tcs.find('"name": "add"') >= 0,
        "tool_calls parsed back: " + tcs)


def test_message_with_name() raises:
    """Message with optional name field."""
    var msg = Message(role="user", content="Hi", name="Alice")
    assert_true(msg.name == "Alice", "name should be set")
    var d = msg.to_dict()
    var name = String(d["name"])
    assert_true(name == "Alice", "dict name should match")


# ══════════════════════════════════════════════════════════════════════════════
# Test 2: ChatRequest
# ══════════════════════════════════════════════════════════════════════════════


def test_chat_request_basic() raises:
    """ChatRequest with messages produces valid dict."""
    var msgs = List[Message]()
    msgs.append(Message.system("S"))
    msgs.append(Message.user("U"))

    var req = ChatRequest(model="gpt-4o", messages=msgs, stream=False)
    var d = req.to_dict()
    assert_true(String(d["model"]) == "gpt-4o", "model should match")
    var is_stream = Int(py=Python.evaluate("lambda v: int(v)")(d["stream"]))
    assert_true(is_stream == 0, "stream should be false")


def test_chat_request_stream() raises:
    """ChatRequest stream=True."""
    var req = ChatRequest(stream=True, temperature=0.0)
    var d = req.to_dict()
    var is_stream = Int(py=Python.evaluate("lambda v: int(v)")(d["stream"]))
    assert_true(is_stream == 1, "stream should be true")
    var temp = Float64(py=Python.evaluate("lambda v: float(v)")(d["temperature"]))
    assert_true(temp == 0.0, "temperature should be 0")


def test_chat_request_defaults() raises:
    """ChatRequest defaults.

    ``model`` defaults to blank ("use the provider's default"), not to a
    model name: it used to default to ``"gpt-4o"``, which silently overrode
    every vendor factory's default (``deepseek_provider().chat(ChatRequest(
    messages=...))`` sent ``gpt-4o`` to DeepSeek and got a 400 back — found
    by ``test_llm_extra_live.mojo`` on the first real vendor call).
    """
    var req = ChatRequest()
    assert_true(req.model == "", "default model is blank (vendor default)")
    assert_true(req.temperature == 0.7, "default temperature 0.7")
    assert_true(req.max_tokens == 4096, "default max_tokens 4096")
    assert_true(req.stream, "default stream True")


# ══════════════════════════════════════════════════════════════════════════════
# Test 3: ChatResponse.from_openai
# ══════════════════════════════════════════════════════════════════════════════


def test_from_openai_content_null_with_tool_calls() raises:
    """``content: null`` is standard traffic for tool-call responses.

    ``String(msg.get("content", ...))`` only covered a *missing* key:
    the OpenAI SDK sends an explicit ``None`` on tool-call turns, so
    ``String(py=None)`` raised TypeError and every SDK-path run crashed
    right after the model decided to call a tool.
    """
    var msg = _make_py_dict()
    _setitem(msg, "role", PythonObject("assistant"))
    _setitem(msg, "content", PythonObject(None))
    _setitem(msg, "tool_calls", _make_py_list())

    var choice = _make_py_dict()
    _setitem(choice, "index", PythonObject(0))
    _setitem(choice, "message", msg)
    _setitem(choice, "finish_reason", PythonObject("tool_calls"))

    var choices_list = _make_py_list()
    _ = choices_list.append(choice)

    var response = _make_py_dict()
    _setitem(response, "model", PythonObject("gpt-4o"))
    _setitem(response, "choices", choices_list)

    var parsed = ChatResponse.from_openai(response)
    assert_true(
        parsed.content == "",
        "null content must parse as empty, got: " + parsed.content,
    )
    assert_true(
        parsed.finish_reason == "tool_calls",
        "finish_reason must come through",
    )


def test_chat_response_from_openai() raises:
    """Parse a realistic OpenAI response dict."""
    var msg = _make_py_dict()
    _setitem(msg, "role", PythonObject("assistant"))
    _setitem(msg, "content", PythonObject("Hello!"))

    var choice = _make_py_dict()
    _setitem(choice, "index", PythonObject(0))
    _setitem(choice, "message", msg)
    _setitem(choice, "finish_reason", PythonObject("stop"))

    var usage = _make_py_dict()
    _setitem(usage, "prompt_tokens", PythonObject(10))
    _setitem(usage, "completion_tokens", PythonObject(5))
    _setitem(usage, "total_tokens", PythonObject(15))

    var choices_list = _make_py_list()
    _ = choices_list.append(choice)

    var response = _make_py_dict()
    _setitem(response, "model", PythonObject("gpt-4o"))
    _setitem(response, "choices", choices_list)
    _setitem(response, "usage", usage)

    var parsed = ChatResponse.from_openai(response)
    assert_true(parsed.content == "Hello!", "content should match")
    assert_true(parsed.model == "gpt-4o", "model should match")
    assert_true(parsed.finish_reason == "stop", "finish_reason should be stop")
    assert_true(parsed.prompt_tokens == 10, "prompt_tokens should be 10")
    assert_true(parsed.completion_tokens == 5, "completion_tokens should be 5")


# ══════════════════════════════════════════════════════════════════════════════
# Test 4: StreamChunk.from_openai_chunk
# ══════════════════════════════════════════════════════════════════════════════


def test_stream_chunk_parse_content() raises:
    """Parse an OpenAI streaming chunk with content delta."""
    var delta = _make_py_dict()
    _setitem(delta, "content", PythonObject("Hello"))

    var choice = _make_py_dict()
    _setitem(choice, "index", PythonObject(0))
    _setitem(choice, "delta", delta)
    _setitem(choice, "finish_reason", PythonObject(""))

    var choices_list = _make_py_list()
    _ = choices_list.append(choice)

    var chunk = _make_py_dict()
    _setitem(chunk, "id", PythonObject("chatcmpl-123"))
    _setitem(chunk, "choices", choices_list)

    var parsed = StreamChunk.from_openai_chunk(chunk)
    assert_true(parsed is not None, "should parse successfully")
    var s = parsed.value().copy()
    assert_true(s.content == "Hello", "content should be Hello")
    assert_true(s.finish_reason == "", "finish_reason should be empty")


def test_stream_chunk_parse_final() raises:
    """Parse final chunk with finish_reason."""
    var delta = _make_py_dict()
    _setitem(delta, "content", PythonObject(""))

    var choice = _make_py_dict()
    _setitem(choice, "index", PythonObject(0))
    _setitem(choice, "delta", delta)
    _setitem(choice, "finish_reason", PythonObject("stop"))

    var choices_list = _make_py_list()
    _ = choices_list.append(choice)

    var chunk = _make_py_dict()
    _setitem(chunk, "choices", choices_list)

    var parsed = StreamChunk.from_openai_chunk(chunk)
    assert_true(parsed is not None, "should parse final chunk")
    var s = parsed.value().copy()
    assert_true(s.content == "", "content should be empty")
    assert_true(s.finish_reason == "stop", "finish_reason should be stop")


def test_stream_chunk_parse_empty_choices() raises:
    """Empty choices list returns None."""
    var chunk = _make_py_dict()
    _setitem(chunk, "choices", _make_py_list())
    var parsed = StreamChunk.from_openai_chunk(chunk)
    assert_true(parsed is None, "empty choices should return None")


def test_stream_chunk_parse_no_content() raises:
    """Chunk without content delta returns None."""
    var delta = _make_py_dict()  # no "content" key

    var choice = _make_py_dict()
    _setitem(choice, "index", PythonObject(0))
    _setitem(choice, "delta", delta)
    _setitem(choice, "finish_reason", PythonObject(""))

    var choices_list = _make_py_list()
    _ = choices_list.append(choice)

    var chunk = _make_py_dict()
    _setitem(chunk, "choices", choices_list)

    var parsed = StreamChunk.from_openai_chunk(chunk)
    # Should return None since no content delta
    assert_true(parsed is None, "no content should return None")


def test_stream_chunk_parse_null_content() raises:
    """A **present** key holding ``null`` still yields a frame.

    Only a *missing* ``content`` key ends the stream, which is why key
    presence can't be inferred from the content string being empty —
    ``content: ""`` is real data (``test_stream_chunk_parse_final``).
    Real providers emit ``null``; a sentinel-based presence check has to
    tell that apart from an absent key.
    """
    var json = Python.import_module("json")
    var chunk = json.loads(
        String(
            "{\"choices\":[{\"index\":0,\"delta\":{\"content\":null},"
            "\"finish_reason\":\"\"}],\"id\":\"x\"}"
        )
    )
    var parsed = StreamChunk.from_openai_chunk(chunk)
    assert_true(parsed is not None, "content: null should still parse")
    var s = parsed.value().copy()
    assert_true(s.content == "", "null content reads as empty string")


# ══════════════════════════════════════════════════════════════════════════════
# Test 4b: from_openai_chunk 与改动前实现逐帧同解（差分）
# ══════════════════════════════════════════════════════════════════════════════


def _legacy_openai_chunk(chunk: PythonObject) raises -> String:
    """``from_openai_chunk`` 在 2026-09-30 那趟优化**之前**的写法。

    保留它当参照实现是有意的：把 6 处 Python 层跨界换成 C 调用（3 处 get、
    3 处 isinstance、1 处 len）之后，逐个分支写断言既啰嗦又容易漏组合，
    差分能一次罩住所有分支。返回 ``NONE`` 或 ``SOME|<content>|<finish_reason>``。
    """
    var builtins = Python.import_module("builtins")

    var choices = chunk.get("choices", PythonObject())
    if Int(py=builtins.isinstance(choices, builtins.list)) == 0:
        return "NONE"
    if Int(py=choices.__len__()) == 0:
        return "NONE"

    var choice = choices[PythonObject(0)]

    var delta = choice.get("delta", PythonObject())
    if Int(py=builtins.isinstance(delta, builtins.dict)) == 0:
        return "NONE"

    var missing = builtins.Ellipsis
    var content_obj = delta.get("content", missing)
    var content: String = ""
    if Int(py=builtins.isinstance(content_obj, builtins.str)) == 1:
        content = String(content_obj)

    if content == "" and content_obj == missing:
        return "NONE"

    var finish_reason = String(choice.get("finish_reason", PythonObject("")))

    return "SOME|" + content + "|" + finish_reason


def _assert_frame_same(
    label: String, payload: String, mut failures: List[String]
) raises:
    """一帧上比对新旧两边；不一致就记一笔，不在中途 raise。"""
    var json = Python.import_module("json")
    var chunk = json.loads(payload)

    var want = _legacy_openai_chunk(chunk)
    var parsed = StreamChunk.from_openai_chunk(chunk)
    var got: String
    if parsed:
        var s = parsed.value().copy()
        got = "SOME|" + s.content + "|" + s.finish_reason
    else:
        got = "NONE"

    if want != got:
        failures.append(label + " want=[" + want + "] got=[" + got + "]")


def test_stream_chunk_malformed_frames_are_skipped_not_fatal() raises:
    """畸形帧必须被**跳过**，而不是把进程带走.

    ⚠️ 这两帧**不进**上面的差分测试：参照实现（改动前那版）在这两帧上会抛
    ``AttributeError`` —— 对非 dict 调 ``.get`` —— 那是旧行为，比不出东西。
    本用例钉的是新实现**应有**的行为：skip，即返回 None。

    ``{"choices":["oops"]}`` 尤其要紧：``choices`` 是合法的 list，但它的元素
    不是 dict。判键存在若走裸 ``PyDict_Contains``，这一帧会**段错误** ——
    CPython 3.14 并不给它做类型检查，它把非 dict 当 dict 读
    （``_Py_dict_lookup`` → ``dictkeys_get_index``）。旧实现在这里抛可捕获的
    异常，而 ``_py_dict_contains`` 的第一版把它变成了一个死进程。
    """
    var json = Python.import_module("json")

    var elem = json.loads('{"choices":["i am not a dict"]}')
    var r1 = StreamChunk.from_openai_chunk(elem)
    assert_true(
        not r1,
        "choices[0] 不是 dict ⇒ 跳过该帧（不能崩；裸 PyDict_Contains 会段错误）",
    )

    # 顶层不是 dict 时同理：旧实现对着 list 调 .get，抛 AttributeError。
    var top = json.loads("[1, 2, 3]")
    var r2 = StreamChunk.from_openai_chunk(top)
    assert_true(not r2, "顶层不是 dict ⇒ 跳过该帧，而不是抛异常")

    # 顺带确认 error 标志没被这些探测留在线程上：紧接其后再做一次
    # Python 层调用，它不该捡到一个属于探测的异常。
    var after = json.loads("1")
    assert_true(
        Int(py=after.__add__(PythonObject(1))) == 2,
        "探测留下的 error 标志已清掉：随后的 Python 调用照常",
    )


def test_stream_chunk_matches_reference_impl() raises:
    """换成的 C 调用必须在**每个分支**上给出与旧实现逐字符相同的解.

    用例专挑坐在分支边界上的帧：键不存在／值是 null／值非 str／容器类型不对／
    空容器／缺 finish_reason。光靠上面几条单帧断言盖不住这些组合，
    而这类替换最容易在「键存在但值不可读」这一格上出错。

    ⚠️ **参照实现故意维持旧行为**，包括把 ``finish_reason: null`` 读成字符串
    ``"None"``（``String(PythonObject(None))`` 的老结果）。那是既有怪癖，不是
    本趟引入的。谁想顺手改掉它，必须先在这里同步改参照实现 —— 差分变红是在提醒
    你去审视这个行为变了，不是让你把这里的断言摘掉。
    """
    var failures = List[String]()

    _assert_frame_same(
        "content:\"\" 空串真帧",
        '{"choices":[{"delta":{"content":""},"finish_reason":null}]}',
        failures,
    )
    _assert_frame_same(
        "content:\"Hi\" 常规帧",
        '{"choices":[{"delta":{"content":"Hi"},"finish_reason":null}]}',
        failures,
    )
    _assert_frame_same(
        "role-only（content 键不存在）",
        '{"choices":[{"delta":{"role":"assistant"},"finish_reason":null}]}',
        failures,
    )
    _assert_frame_same(
        "content:null（存在但非 str）",
        '{"choices":[{"delta":{"content":null},"finish_reason":""}]}',
        failures,
    )
    _assert_frame_same(
        "content:123（存在且非 str 的数字）",
        '{"choices":[{"delta":{"content":123},"finish_reason":null}]}',
        failures,
    )
    _assert_frame_same(
        "delta 为空 dict + finish_reason",
        '{"choices":[{"delta":{},"finish_reason":"stop"}]}',
        failures,
    )
    _assert_frame_same(
        "缺 finish_reason 键",
        '{"choices":[{"delta":{"content":"x"}}]}',
        failures,
    )
    _assert_frame_same(
        "choices 为空 list",
        '{"choices":[]}',
        failures,
    )
    _assert_frame_same(
        "choices 不是 list",
        '{"choices":"oops"}',
        failures,
    )
    _assert_frame_same(
        "缺 choices 键",
        '{}',
        failures,
    )
    _assert_frame_same(
        "缺 delta 键",
        '{"choices":[{"finish_reason":"stop"}]}',
        failures,
    )
    _assert_frame_same(
        "delta 不是 dict",
        '{"choices":[{"delta":"oops"}]}',
        failures,
    )
    _assert_frame_same(
        "content 含换行与引号",
        '{"choices":[{"delta":{"content":"a\\nb \\"q\\""},"finish_reason":"length"}]}',
        failures,
    )
    _assert_frame_same(
        "finish_reason 为 null",
        '{"choices":[{"delta":{"content":"y"},"finish_reason":null}]}',
        failures,
    )
    _assert_frame_same(
        "choices 有 2 个元素（只取 0）",
        '{"choices":[{"delta":{"content":"first"}},{"delta":{"content":"second"}}]}',
        failures,
    )
    _assert_frame_same(
        "[DONE] 哨兵（无 choices）",
        '{"id":"x","object":"chat.completion.chunk"}',
        failures,
    )

    var report = ""
    for i in range(len(failures)):
        report += failures[i] + " ; "
    assert_true(
        len(failures) == 0,
        "新实现与参照实现在 "
        + String(len(failures))
        + " 帧上不一致 → "
        + report,
    )


# ══════════════════════════════════════════════════════════════════════════════
# Test 5: Message sequence construction
# ══════════════════════════════════════════════════════════════════════════════


def test_message_sequence() raises:
    """Build a full conversation sequence."""
    var msgs = List[Message]()
    msgs.append(Message.system("You are a translator"))
    msgs.append(Message.user("Hello"))
    msgs.append(Message.assistant("你好"))
    msgs.append(Message.user("Thank you"))

    assert_true(len(msgs) == 4, "should have 4 messages")
    assert_true(msgs[0].role == "system", "first role system")
    assert_true(msgs[1].role == "user", "second role user")
    assert_true(msgs[2].role == "assistant", "third role assistant")
    assert_true(msgs[3].content == "Thank you", "fourth content matches")


# ══════════════════════════════════════════════════════════════════════════════
# Test 6: OpenAIProvider construction (smoke test)
# ══════════════════════════════════════════════════════════════════════════════


def test_openai_provider_construction() raises:
    """OpenAIProvider constructs natively (no openai package required)."""
    from nova.llm.provider import OpenAIProvider

    # Construct with no API key (reads env var)
    var provider = OpenAIProvider()
    assert_true(provider.default_model == "gpt-4o", "default model gpt-4o")


def test_openai_provider_custom() raises:
    """OpenAIProvider with custom settings."""
    from nova.llm.provider import OpenAIProvider

    var provider = OpenAIProvider(
        api_key="sk-test",
        base_url="https://api.openai.com/v1",
        default_model="gpt-3.5-turbo",
    )
    assert_true(provider.default_model == "gpt-3.5-turbo", "custom default model")


# ══════════════════════════════════════════════════════════════════════════════
# Test 6: per-frame SSE extraction
# ══════════════════════════════════════════════════════════════════════════════


def test_openai_json_parse() raises:
    """From_openai_json reads every field off native-HTTP JSON:
    content, finish_reason, model, usage, reasoning fallback and
    tool_calls serialization (auto-str pins)."""
    var v = loads(
        '{"model":"gpt-4o","choices":[{"message":{"role":"assistant",'
        '"content":"Hello JSON"},"finish_reason":"stop"}],'
        '"usage":{"prompt_tokens":10,"completion_tokens":5}}'
    )
    var r = ChatResponse.from_openai_json(v)
    assert_true(r.content == "Hello JSON", "json content: " + r.content)
    assert_true(r.model == "gpt-4o", "json model: " + r.model)
    assert_true(r.finish_reason == "stop", "json finish: " + r.finish_reason)
    assert_true(r.prompt_tokens == 10, "json prompt tokens")
    assert_true(r.completion_tokens == 5, "json completion tokens")
    # reasoning fallback when content is null
    var v2 = loads(
        '{"model":"qwen3","choices":[{"message":{"content":null,'
        '"reasoning_content":"thinking..."},"finish_reason":"stop"}]}'
    )
    var r2 = ChatResponse.from_openai_json(v2)
    assert_true(r2.content == "thinking...", "reasoning fallback: " + r2.content)
    # tool_calls serialized; finish reason carried
    var v3 = loads(
        '{"model":"m","choices":[{"message":{"content":null,'
        '"tool_calls":[{"id":"c1","type":"function",'
        '"function":{"name":"add","arguments":"{}"}}]},'
        '"finish_reason":"tool_calls"}]}'
    )
    var r3 = ChatResponse.from_openai_json(v3)
    assert_true(r3.tool_calls.find('"name":"add"') >= 0, "tool calls serialized: " + r3.tool_calls)
    assert_true(r3.finish_reason == "tool_calls", "tool finish: " + r3.finish_reason)


def test_openai_sse_frames() raises:
    """From_openai_sse parses each frame shape: content delta, final
    stop, tool-call fragments, reasoning fallback, [DONE] sentinel
    and empty frames yielding None (auto-str pins)."""
    # content delta frame
    var c = StreamChunk.from_openai_sse(
        '{"choices":[{"delta":{"content":"Hi"},"finish_reason":null}]}'
    )
    assert_true(c is not None, "content frame parses")
    assert_true(c.value().content == "Hi", "sse content: " + c.value().content)
    # final frame with finish_reason
    var f = StreamChunk.from_openai_sse(
        '{"choices":[{"delta":{},"finish_reason":"stop"}]}'
    )
    assert_true(f is not None, "final frame parses")
    assert_true(f.value().finish_reason == "stop", "sse finish: " + f.value().finish_reason)
    # tool_calls fragment frame
    var t = StreamChunk.from_openai_sse(
        '{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"t1"}]}}]}'
    )
    assert_true(t is not None, "tool_calls frame parses")
    assert_true(t.value().tool_calls_delta.find("t1") >= 0,
        "tool fragment carried: " + t.value().tool_calls_delta)
    # reasoning fallback frame
    var r = StreamChunk.from_openai_sse(
        '{"choices":[{"delta":{"reasoning_content":"chain"}}]}'
    )
    assert_true(r is not None, "reasoning frame parses")
    assert_true(r.value().content == "chain", "reasoning surfaced: " + r.value().content)
    # [DONE] sentinel and empty frame both yield None
    var done = StreamChunk.from_openai_sse("[DONE]")
    assert_true(done is None, "[DONE] yields None")
    var empty = StreamChunk.from_openai_sse('{"choices":[{"delta":{}}]}')
    assert_true(empty is None, "all-empty frame yields None")
    var noch = StreamChunk.from_openai_sse('{"object":"chat.chunk"}')
    assert_true(noch is None, "no-choices frame yields None")


def test_frame_usage_openai() raises:
    """Usage off OpenAI stream frames — one call per stream frame."""
    var trailer = String(
        "{\"id\":\"x\",\"model\":\"gpt-4o-mini\",\"choices\":[],"
        "\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":7}}"
    )
    var u = _extract_openai_usage(trailer)
    assert_true(u.present, "trailer frame reports usage")
    assert_true(u.model == "gpt-4o-mini", "model read off the frame")
    assert_true(u.prompt == 11, "prompt tokens")
    assert_true(u.completion == 7, "completion tokens")

    # Every content frame goes through here too, and must answer "nothing".
    var content = String(
        "{\"id\":\"x\",\"model\":\"gpt-4o-mini\","
        "\"choices\":[{\"delta\":{\"content\":\"Hi\"}}]}"
    )
    assert_true(
        not _extract_openai_usage(content).present,
        "content frame reports no usage",
    )
    # Sentinels have to survive the trip without raising.
    assert_true(
        not _extract_openai_usage(String("[DONE]")).present,
        "the [DONE] sentinel reports no usage",
    )


def test_frame_usage_anthropic() raises:
    """Anthropic splits usage across message_start and message_delta."""
    var start = String(
        "{\"type\":\"message_start\",\"message\":{\"model\":\"claude-3\","
        "\"usage\":{\"input_tokens\":42}}}"
    )
    var s = _extract_anthropic_usage(String("message_start"), start)
    assert_true(s.present, "message_start reports usage")
    assert_true(s.model == "claude-3", "model from the embedded message")
    assert_true(s.prompt == 42, "input tokens from the embedded message")
    assert_true(s.completion == 0, "no top-level usage on message_start")

    var delta = String(
        "{\"type\":\"message_delta\",\"usage\":{\"output_tokens\":9}}"
    )
    var d = _extract_anthropic_usage(String("message_delta"), delta)
    assert_true(d.present, "message_delta reports usage")
    assert_true(d.completion == 9, "output tokens")
    assert_true(d.model == "", "message_delta carries no model")

    # The same payload landing as a content event is not a usage report.
    assert_true(
        not _extract_anthropic_usage(
            String("content_block_delta"), start
        ).present,
        "content frames report no usage",
    )
    assert_true(
        not _extract_anthropic_usage(
            String("message_delta"), String("{\"type\":\"message_delta\"}")
        ).present,
        "a message_delta without usage reports nothing",
    )


def test_anthropic_delta_text() raises:
    """``delta.text`` extraction — one call per content frame."""
    var with_text = String(
        "{\"type\":\"content_block_delta\",\"index\":0,"
        "\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi\"}}"
    )
    assert_true(_anthropic_delta_text(with_text) == "Hi", "text_delta text")
    assert_true(
        _anthropic_delta_text(String("{\"type\":\"content_block_delta\"}")) == "",
        "a frame without delta yields empty",
    )
    assert_true(_anthropic_delta_text(String("")) == "", "empty payload")


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def test_anthropic_response_normalized() raises:
    """``from_anthropic`` normalises the wire shape into the neutral
    response: text blocks concatenated, tool_use blocks rewritten into
    the neutral tool_calls array (type "function", arguments JSON),
    usage read off input/output_tokens, stop_reason mapped."""
    # Text-only: content concatenated in block order, usage mapped.
    var v = loads(
        '{"id":"msg_1","type":"message","role":"assistant",'
        '"model":"claude-sonnet-4",'
        '"content":[{"type":"text","text":"Hello!"},'
        '{"type":"text","text":" Again"}],'
        '"stop_reason":"end_turn",'
        '"usage":{"input_tokens":12,"output_tokens":6}}'
    )
    var r = ChatResponse.from_anthropic(v)
    assert_true(r.content == "Hello! Again", "text blocks concatenated: " + r.content)
    assert_true(r.model == "claude-sonnet-4", "model carried")
    assert_true(r.prompt_tokens == 12, "input_tokens -> prompt_tokens")
    assert_true(r.completion_tokens == 6, "output_tokens -> completion_tokens")
    assert_true(r.finish_reason == "stop", "end_turn mapped: " + r.finish_reason)
    assert_true(r.tool_calls == "", "no tool blocks -> empty tool_calls")

    # tool_use block: neutralised into the OpenAI-compatible shape.
    var v2 = loads(
        '{"id":"msg_2","model":"claude-sonnet-4",'
        '"content":[{"type":"text","text":"calling"},'
        '{"type":"tool_use","id":"t1","name":"add",'
        '"input":{"a":1,"b":2}}],'
        '"stop_reason":"tool_use",'
        '"usage":{"input_tokens":3,"output_tokens":4}}'
    )
    var r2 = ChatResponse.from_anthropic(v2)
    assert_true(r2.content == "calling", "text before the tool block kept")
    print("DEBUG tc=" + r2.tool_calls)
    assert_true(r2.tool_calls.find('"type":"function"') >= 0,
        "no provider spelling leak: " + r2.tool_calls)
    assert_true(r2.tool_calls.find('"name":"add"') >= 0, "tool name carried")
    assert_true(r2.tool_calls.find('\\\"a\\\":1') >= 0 and r2.tool_calls.find('\\\"b\\\":2') >= 0,
        "tool arguments are the dumped input, not an empty object")
    print("DEBUG tool_calls=" + r2.tool_calls)
    assert_true(r2.finish_reason == "tool_calls", "tool_use stop mapped")

    # Plain-string content (some proxies send it) is not dropped.
    var v3 = loads(
        '{"model":"m","content":"plain string","stop_reason":"end_turn"}'
    )
    var r3 = ChatResponse.from_anthropic(v3)
    assert_true(r3.content == "plain string", "string content kept")

def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_message_system")
    tests.append("test_message_user")
    tests.append("test_message_assistant")
    tests.append("test_message_to_dict")
    tests.append("test_message_with_name")
    tests.append("test_chat_request_basic")
    tests.append("test_chat_request_stream")
    tests.append("test_chat_request_defaults")
    tests.append("test_chat_response_from_openai")
    tests.append("test_from_openai_content_null_with_tool_calls")
    tests.append("test_stream_chunk_parse_content")
    tests.append("test_stream_chunk_parse_final")
    tests.append("test_stream_chunk_parse_empty_choices")
    tests.append("test_stream_chunk_parse_no_content")
    tests.append("test_stream_chunk_parse_null_content")
    tests.append("test_stream_chunk_matches_reference_impl")
    tests.append("test_stream_chunk_malformed_frames_are_skipped_not_fatal")
    tests.append("test_message_sequence")
    tests.append("test_openai_provider_construction")
    tests.append("test_openai_provider_custom")
    tests.append("test_openai_json_parse")
    tests.append("test_openai_sse_frames")
    tests.append("test_frame_usage_openai")
    tests.append("test_frame_usage_anthropic")
    tests.append("test_anthropic_response_normalized")
    tests.append("test_anthropic_delta_text")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_message_system":
                test_message_system()
            if name == "test_message_user":
                test_message_user()
            if name == "test_message_assistant":
                test_message_assistant()
            if name == "test_message_to_dict":
                test_message_to_dict()
            if name == "test_message_with_name":
                test_message_with_name()
            if name == "test_chat_request_basic":
                test_chat_request_basic()
            if name == "test_chat_request_stream":
                test_chat_request_stream()
            if name == "test_chat_request_defaults":
                test_chat_request_defaults()
            if name == "test_chat_response_from_openai":
                test_chat_response_from_openai()
            elif name == "test_from_openai_content_null_with_tool_calls":
                test_from_openai_content_null_with_tool_calls()
            if name == "test_stream_chunk_parse_content":
                test_stream_chunk_parse_content()
            if name == "test_stream_chunk_parse_final":
                test_stream_chunk_parse_final()
            if name == "test_stream_chunk_parse_empty_choices":
                test_stream_chunk_parse_empty_choices()
            if name == "test_stream_chunk_parse_no_content":
                test_stream_chunk_parse_no_content()
            if name == "test_stream_chunk_parse_null_content":
                test_stream_chunk_parse_null_content()
            if name == "test_stream_chunk_matches_reference_impl":
                test_stream_chunk_matches_reference_impl()
            if name == "test_message_sequence":
                test_message_sequence()
            if name == "test_stream_chunk_malformed_frames_are_skipped_not_fatal":
                test_stream_chunk_malformed_frames_are_skipped_not_fatal()
            if name == "test_openai_provider_construction":
                test_openai_provider_construction()
            if name == "test_openai_provider_custom":
                test_openai_provider_custom()
            if name == "test_openai_sse_frames":
                test_openai_sse_frames()
            if name == "test_openai_json_parse":
                test_openai_json_parse()
            if name == "test_frame_usage_openai":
                test_frame_usage_openai()
            if name == "test_frame_usage_anthropic":
                test_frame_usage_anthropic()
            if name == "test_anthropic_delta_text":
                test_anthropic_delta_text()
            if name == "test_anthropic_response_normalized":
                test_anthropic_response_normalized()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
