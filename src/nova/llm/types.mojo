"""LLM type definitions — messages, requests, responses, stream chunks.

All types follow OpenAI-compatible schema by default.  Anthropic and
other providers are mapped into this neutral representation at the
provider layer.

Types use ``Movable, Copyable`` (never ``ImplicitlyCopyable``) to
avoid synthetic ``__init__`` conflicts in Mojo 1.0b2.
"""

from std.collections import List, Dict, Optional
from std.ffi import external_call
from std.python import Python, PythonObject
from json.prelude import loads, dumps, Value
from json.value import Value as JsonValue

from nova.py_capi import py_dict_contains


# ══════════════════════════════════════════════════════════════════════════════
# Anthropic helpers
# ══════════════════════════════════════════════════════════════════════════════


def _map_anthropic_stop(reason: String) -> String:
    """Map Anthropic ``stop_reason`` to the neutral finish reason.

    Anthropic stop reasons: ``end_turn`` (model finished), ``max_tokens``
    (hit the token cap), ``stop_sequence`` (an injected stop string was
    found), ``tool_use`` (a tool call was requested), ``refusal``.
    """
    if reason == "end_turn":
        return "stop"
    if reason == "max_tokens":
        return "length"
    if reason == "stop_sequence":
        return "stop"
    if reason == "tool_use":
        return "tool_calls"
    return reason


def _object_has(obj: Value, key: String) raises -> Bool:
    """Return True if *obj* (a JSON object) contains *key*."""
    if not obj.is_object():
        return False
    var keys = obj.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def _object_string(obj: Value, key: String) raises -> String:
    """Return ``obj[key]`` as a string, or ``""`` when missing or not a
    string (e.g. ``content: null`` on reasoning models)."""
    try:
        if not _object_has(obj, key):
            return String("")
        var v = obj[key]
        if v.is_string():
            return v.string_value()
    except:
        pass
    return String("")


# ══════════════════════════════════════════════════════════════════════════════
# Message
# ══════════════════════════════════════════════════════════════════════════════


struct Message(Movable, Copyable):
    """A chat message with role and content.

    Follows the OpenAI chat format::

        Message.system("You are helpful")
        Message.user("Hello")
        Message.assistant("Hi there")

    Args:
        role: One of ``"system"``, ``"user"``, ``"assistant"``, ``"tool"``.
        content: Message text.
        name: Optional participant name (for multi-user convos).
        tool_call_id: For ``role="tool"``, the associated tool call id.
        tool_calls: JSON-serialized tool calls string (for ``role="assistant"``).
    """
    var role: String
    var content: String
    var name: String
    var tool_call_id: String
    var tool_calls: String

    def __init__(out self) raises:
        self.role = ""
        self.content = ""
        self.name = ""
        self.tool_call_id = ""
        self.tool_calls = ""

    def __init__(
        out self,
        role: String,
        content: String = "",
        name: String = "",
        tool_call_id: String = "",
        tool_calls: String = "",
    ) raises:
        self.role = role
        self.content = content
        self.name = name
        self.tool_call_id = tool_call_id
        self.tool_calls = tool_calls

    @staticmethod
    def system(content: String) raises -> Self:
        return Self(role="system", content=content)

    @staticmethod
    def user(content: String) raises -> Self:
        return Self(role="user", content=content)

    @staticmethod
    def assistant(content: String) raises -> Self:
        return Self(role="assistant", content=content)

    def to_dict(self) raises -> PythonObject:
        """Convert to Python dict for API interop."""
        var d = Python.dict()
        _ = d.__setitem__("role", value=PythonObject(self.role))
        _ = d.__setitem__("content", value=PythonObject(self.content))
        if self.name != "":
            _ = d.__setitem__("name", value=PythonObject(self.name))
        if self.tool_call_id != "":
            _ = d.__setitem__("tool_call_id", value=PythonObject(self.tool_call_id))
        if self.tool_calls != "":
            var py_tc = Python.import_module("json").loads(
                PythonObject(self.tool_calls)
            )
            _ = d.__setitem__("tool_calls", value=py_tc)
        return d


# ══════════════════════════════════════════════════════════════════════════════
# ChatRequest
# ══════════════════════════════════════════════════════════════════════════════


struct ChatRequest(Movable, Copyable):
    """Chat completion request parameters.

    Args:
        model: Model name (e.g. ``"gpt-4o"``, ``"claude-sonnet-4"``).
            Blank (default) means "use the provider's default model" —
            every provider resolves a blank model through its
            ``default_model``, so vendor factories
            (``deepseek_provider()`` & friends) work with the request's
            model left unset.  It used to default to ``"gpt-4o"``, which
            silently overrode every vendor default and 400'd at the first
            vendor whose API rejects that name.
        messages: Conversation history as ``List[Message]``.
        temperature: Sampling temperature (0.0-2.0, default 0.7).
        max_tokens: Maximum completion tokens.
        stream: Whether to stream the response (default True).
        tools: JSON-serialized OpenAI ``tools`` array (function-calling
            schemas).  Empty (default) omits ``tools`` from the payload.
        response_format: Structured output control.  One of: ``""`` (no
            constraint), ``"json_object"``, ``"json_schema"``, a bare JSON
            Schema object, or a full ``{"type":...}`` response_format object.
            See :func:`nova.llm.structured.render_response_format`.  Empty
            (default) omits ``response_format`` from the payload.
    """
    var model: String
    var messages: List[Message]
    var temperature: Float64
    var max_tokens: Int
    var stream: Bool
    var tools: String
    var response_format: String

    def __init__(
        out self,
        model: String = "",
        messages: List[Message] = List[Message](),
        temperature: Float64 = 0.7,
        max_tokens: Int = 4096,
        stream: Bool = True,
        tools: String = "",
        response_format: String = "",
    ) raises:
        self.model = model
        self.messages = messages.copy()
        self.temperature = temperature
        self.max_tokens = max_tokens
        self.stream = stream
        self.tools = tools
        self.response_format = response_format

    def to_dict(self) raises -> PythonObject:
        """Convert to Python dict for API interop."""
        var d = Python.dict()
        _ = d.__setitem__("model", value=PythonObject(self.model))
        _ = d.__setitem__("temperature", value=PythonObject(self.temperature))
        _ = d.__setitem__("max_tokens", value=PythonObject(self.max_tokens))
        _ = d.__setitem__("stream", value=PythonObject(self.stream))

        # Convert messages to Python list of dicts
        var py_messages = Python.list()
        for i in range(len(self.messages)):
            _ = py_messages.append(self.messages[i].to_dict())
        _ = d.__setitem__("messages", value=py_messages)

        return d


# ══════════════════════════════════════════════════════════════════════════════
# ChatResponse
# ══════════════════════════════════════════════════════════════════════════════


struct ChatResponse(Movable, Copyable):
    """Non-streaming chat completion response.

    Args:
        content: Full response text.
        model: Model that generated the response.
        finish_reason: ``"stop"``, ``"length"``, or ``"tool_calls"``.
        prompt_tokens: Prompt tokens reported by ``usage`` (0 when the
            server reported none).
        completion_tokens: Completion tokens reported by ``usage``.
        tool_calls: JSON-serialized assistant ``message.tool_calls`` array
            (empty when the model did not request any tool).
    """
    var content: String
    var model: String
    var finish_reason: String
    var prompt_tokens: Int
    var completion_tokens: Int
    var tool_calls: String

    def __init__(
        out self,
        content: String = "",
        model: String = "",
        finish_reason: String = "stop",
        prompt_tokens: Int = 0,
        completion_tokens: Int = 0,
        tool_calls: String = "",
    ) raises:
        self.content = content
        self.model = model
        self.finish_reason = finish_reason
        self.prompt_tokens = prompt_tokens
        self.completion_tokens = completion_tokens
        self.tool_calls = tool_calls

    @staticmethod
    def from_openai(response: PythonObject) raises -> Self:
        """Parse from OpenAI Python SDK response object."""
        var choice = response["choices"][PythonObject(0)]
        var msg = choice["message"]

        # ``content`` is an explicit None on tool-call turns (standard
        # traffic): dict.get only covers a *missing* key, and String(py=None)
        # rendered the literal "None" as the assistant message.
        var cv = msg.get("content", PythonObject(""))
        var content = "" if cv == PythonObject(None) else String(py=cv)
        var model = String(response.get("model", PythonObject("")))
        var finish = String(choice.get("finish_reason", PythonObject("stop")))

        var usage = response.get("usage", PythonObject())
        # Same substitution as in ``from_openai_chunk``: ask Python directly
        # instead of compiling a lambda.
        var builtins = Python.import_module("builtins")
        var has_usage = Int(py=builtins.isinstance(usage, builtins.dict))
        var prompt_tokens = Int(py=usage.get("prompt_tokens", PythonObject(0))) if has_usage == 1 else 0
        var completion_tokens = Int(py=usage.get("completion_tokens", PythonObject(0))) if has_usage == 1 else 0

        return Self(
            content=content, model=model,
            finish_reason=finish,
            prompt_tokens=prompt_tokens,
            completion_tokens=completion_tokens,
        )

    @staticmethod
    def from_anthropic(val: Value) raises -> Self:
        """Parse from an Anthropic Messages API response.

        The Anthropic response shape differs from OpenAI::

            {
              "id": "msg_...",
              "type": "message",
              "role": "assistant",
              "model": "claude-sonnet-4",
              "content": [{"type": "text", "text": "Hello!"}],
              "stop_reason": "end_turn",
              "usage": {"input_tokens": 12, "output_tokens": 6}
            }

        Text content blocks are concatenated in order.  ``tool_use`` blocks
        (including forced structured-output calls) are normalized into the
        neutral ``tool_calls`` JSON array in OpenAI-compatible shape, so
        callers see ``[{"type":"function","function":{"name":...,"arguments":
        "..."}}]`` regardless of provider.  ``stop_reason`` is mapped to the
        neutral finish reason via :func:`_map_anthropic_stop`.
        """
        var content = ""
        var tool_calls_arr = loads("[]")
        try:
            var content_val = val["content"]
            if content_val.is_array():
                var blocks = content_val.array_items()
                for i in range(len(blocks)):
                    var blk = blocks[i].copy()
                    if not blk.is_object():
                        continue
                    var type_val = blk["type"]
                    if type_val.is_string() and type_val.string_value() == "text":
                        var text_val = blk["text"]
                        if text_val.is_string():
                            content += text_val.string_value()
                    elif (
                        type_val.is_string()
                        and type_val.string_value() == "tool_use"
                    ):
                        var tc_entry = loads("{}")
                        var tc_id = ""
                        var tc_name = ""
                        var tc_args = "{}"
                        try:
                            tc_id = blk["id"].string_value()
                        except:
                            pass
                        try:
                            tc_name = blk["name"].string_value()
                        except:
                            pass
                        try:
                            tc_args = dumps(blk["input"])
                        except:
                            pass
                        tc_entry.set("id", Value(tc_id))
                        tc_entry.set("type", Value("function"))
                        var tc_fn = loads("{}")
                        tc_fn.set("name", Value(tc_name))
                        tc_fn.set("arguments", Value(tc_args))
                        tc_entry.set("function", tc_fn)
                        tool_calls_arr.append(tc_entry)
            elif content_val.is_string():
                content = content_val.string_value()
        except e:
            # The per-field accesses below already tolerate missing keys;
            # reaching here means a structurally unexpected response.
            # Dropping everything accumulated (content + tool_calls) and
            # returning blank used to look exactly like "the model said
            # nothing" — keep the partial parse and say so on stderr.
            Python.import_module("sys").stderr.write(
                "nova.llm: anthropic response parse failed mid-stream ("
                + String(e)
                + "); keeping the content accumulated so far\n"
            )

        var tool_calls = ""
        if tool_calls_arr.array_count() > 0:
            tool_calls = dumps(tool_calls_arr)

        var model = ""
        try:
            model = val["model"].string_value()
        except:
            pass

        var finish = "stop"
        try:
            var stop_reason = val["stop_reason"].string_value()
            finish = _map_anthropic_stop(stop_reason)
        except:
            pass

        var prompt_tokens = 0
        var completion_tokens = 0
        try:
            var usage = val["usage"]
            if usage.is_object():
                prompt_tokens = Int(usage["input_tokens"].int_value())
                completion_tokens = Int(usage["output_tokens"].int_value())
        except:
            pass

        return Self(
            content=content, model=model,
            finish_reason=finish,
            prompt_tokens=prompt_tokens,
            completion_tokens=completion_tokens,
            tool_calls=tool_calls,
        )

    @staticmethod
    def from_openai_json(val: Value) raises -> Self:
        """Parse from an OpenAI-compatible JSON response (native HTTP).

        Handles the wire shape returned by ``/chat/completions``::

            {
              "id": "chatcmpl-...",
              "model": "gpt-4o",
              "choices": [{
                "index": 0,
                "message": {"role": "assistant", "content": "Hello!"},
                "finish_reason": "stop"
              }],
              "usage": {"prompt_tokens": 10, "completion_tokens": 5}
            }

        A ``content`` of ``null`` (tool-calling models) yields an empty
        string; missing ``usage`` yields zero token counts.  Reasoning
        models (Qwen3 / DeepSeek-R1 / ...) return ``content: null`` and
        stream their chain of thought in ``reasoning_content`` /
        ``reasoning`` — when ``content`` is empty those fields are used
        as the reply.  The assistant ``message.tool_calls`` array (when
        present) is serialized back to JSON in :attr:`tool_calls`.
        """
        var content = ""
        var finish = "stop"
        try:
            var choices = val["choices"]
            if choices.is_array() and choices.array_count() > 0:
                var choice = choices[0].copy()
                if _object_has(choice, "message"):
                    var msg = choice["message"]
                    if _object_has(msg, "content"):
                        var cv = msg["content"]
                        if cv.is_string():
                            content = cv.string_value()
                    if content == "":
                        var reasoning = _object_string(msg, "reasoning_content")
                        if reasoning == "":
                            reasoning = _object_string(msg, "reasoning")
                        content = reasoning
                if _object_has(choice, "finish_reason"):
                    var fr = choice["finish_reason"]
                    if fr.is_string():
                        finish = fr.string_value()
        except:
            pass

        var model = ""
        try:
            if _object_has(val, "model"):
                model = val["model"].string_value()
        except:
            pass

        var prompt_tokens = 0
        var completion_tokens = 0
        try:
            var usage = val["usage"]
            if usage.is_object():
                if _object_has(usage, "prompt_tokens"):
                    prompt_tokens = Int(usage["prompt_tokens"].int_value())
                if _object_has(usage, "completion_tokens"):
                    completion_tokens = Int(usage["completion_tokens"].int_value())
        except:
            pass

        var tool_calls = ""
        try:
            var choices = val["choices"]
            if choices.is_array() and choices.array_count() > 0:
                var choice = choices[0].copy()
                if _object_has(choice, "message"):
                    var msg = choice["message"]
                    if _object_has(msg, "tool_calls"):
                        var tcv = msg["tool_calls"]
                        if tcv.is_array():
                            tool_calls = dumps(tcv)
        except:
            pass

        return Self(
            content=content, model=model,
            finish_reason=finish,
            prompt_tokens=prompt_tokens,
            completion_tokens=completion_tokens,
            tool_calls=tool_calls,
        )


# ══════════════════════════════════════════════════════════════════════════════
# StreamChunk
# ══════════════════════════════════════════════════════════════════════════════


def _py_is_str(obj: PythonObject) raises -> Bool:
    """True when *obj* is a ``str`` (subclasses included).

    ``PyUnicode_GetLength`` type-checks as part of its own work and reports
    anything else as ``-1``, which is what makes the ``builtins.str`` type
    object unnecessary here. The error flag it sets on a wrong type is
    dropped before returning — the caller's next Python-level call would
    otherwise trip over an exception belonging to this probe.
    """
    if external_call["PyUnicode_GetLength", Int64](obj) < 0:
        _ = external_call["PyErr_Clear", NoneType]()
        return False
    return True


def _py_list_size(lst: PythonObject) raises -> Int:
    """``len(lst)``, or ``-1`` when *lst* is not a list.

    Args:
        lst: Candidate Python object.

    Returns:
        The element count, or ``-1`` for a non-list. ``PyList_Size`` does
        type-check, which is what lets it stand in for an ``isinstance``
        guard; the error flag it sets on a wrong type is dropped here for
        the same reason as in :func:`_py_is_str`.
    """
    var n = Int(external_call["PyList_Size", Int64](lst))
    if n < 0:
        _ = external_call["PyErr_Clear", NoneType]()
    return n


struct StreamChunk(Movable, Copyable):
    """A single chunk from a streaming chat completion.

    Args:
        content: Delta content (may be empty for non-content chunks).
        finish_reason: ``""`` until final chunk, then ``"stop"`` etc.
        index: Choice index (always 0 for non-multi-completion usage).
        tool_calls_delta: This frame's ``delta.tool_calls`` fragments as
            JSON (OpenAI streams tool calls split across frames); ``""``
            for content-only frames.  Callers that need the whole tool
            call must accumulate fragments across the stream.
        tool_calls_json: The accumulated, complete ``tool_calls`` array
            JSON.  Only meaningful on the final chunk of a stream
            (``_parse_openai_sse`` attaches it after merging every
            frame's ``tool_calls_delta``); ``""`` elsewhere.
    """
    var content: String
    var finish_reason: String
    var index: Int
    var tool_calls_delta: String
    var tool_calls_json: String

    def __init__(
        out self,
        content: String = "",
        finish_reason: String = "",
        index: Int = 0,
        tool_calls_delta: String = "",
        tool_calls_json: String = "",
    ) raises:
        self.content = content
        self.finish_reason = finish_reason
        self.index = index
        self.tool_calls_delta = tool_calls_delta
        self.tool_calls_json = tool_calls_json

    @staticmethod
    def from_openai_chunk(chunk: PythonObject) raises -> Optional[Self]:
        """Parse from OpenAI streaming chunk object.

        Returns ``None`` when the chunk has no delta content (e.g.
        the final ``[DONE]`` sentinel or empty deltas).
        """
        # What follows used to reach for a compiled ``evaluate`` for every
        # type test and length. It compiles source **per call**, and that
        # compile dwarfs the call itself (~209x) — which is how a single
        # frame came to cost ~75 µs.
        #
        # The type tests then went through ``builtins.str`` / ``list`` /
        # ``dict``, which meant an ``import_module`` (397 ns) **plus** an
        # attribute lookup (101 ns each) every frame — the largest single
        # item left. Each of the three C calls below type-checks as part of
        # its own work and reports a wrong type as ``-1``, so the type
        # objects, and the import that fetched them, are gone entirely.
        # See the helper docstrings.
        if not py_dict_contains(chunk, "choices"):
            return Optional[Self]()
        var choices = chunk[PythonObject("choices")]

        # ``-1`` is "not a list", ``0`` is "empty" — both skip, and both
        # have to be settled before the ``choices[0]`` right below.
        if _py_list_size(choices) <= 0:
            return Optional[Self]()

        var choice = choices[PythonObject(0)]
        if not py_dict_contains(choice, "delta"):
            return Optional[Self]()
        var delta = choice[PythonObject("delta")]
        # A non-dict ``delta`` used to be caught by an ``isinstance`` guard
        # here; ``py_dict_contains`` now rejects it the same way — and,
        # unlike the first cut of that helper, without segfaulting.

        # The three-way answer this has to give, unchanged from the sentinel
        # it used to use: key absent ⇒ skip the frame; key present but not a
        # str (``content: null`` is real traffic) ⇒ carry an empty string;
        # key present and a str ⇒ carry its value. Note that an empty-content
        # frame carries real data and must survive — see
        # ``test_stream_chunk_parse_null_content``.
        var content: String = ""
        if py_dict_contains(delta, "content"):
            var content_obj = delta[PythonObject("content")]
            if _py_is_str(content_obj):
                content = String(content_obj)
        else:
            # No content delta — skip
            return Optional[Self]()

        # An absent ``finish_reason`` reads as "" — exactly what the old
        # ``get``'s default produced. A *present* one, ``None`` included,
        # still goes through ``String()`` as before.
        var finish_reason = ""
        if py_dict_contains(choice, "finish_reason"):
            finish_reason = String(choice[PythonObject("finish_reason")])

        return Optional[Self](Self(
            content=content,
            finish_reason=finish_reason,
            index=0,
        ))

    @staticmethod
    def from_anthropic_sse(event: String, data: Value) raises -> Optional[Self]:
        """Parse from an Anthropic streaming (SSE) frame.

        Anthropic streams SSE events, one JSON payload per ``data:`` line.
        Only two events carry observable state for us:

        - ``content_block_delta`` with ``delta.type == "text_delta"``
          yields a content token (``delta.text``).
        - ``message_delta`` carries the final ``delta.stop_reason``.

        ``message_start``, ``content_block_start``, ``ping`` and
        ``message_stop`` frames return ``None`` (no content, no stop).

        Args:
            event: The SSE ``event:`` name (e.g. ``"content_block_delta"``).
            data: The parsed JSON payload of the ``data:`` line.

        Returns:
            ``Optional[Self]`` — a chunk for content deltas and the final
            stop event, ``None`` for all other frames.
        """
        if event == "content_block_delta":
            try:
                var delta = data["delta"]
                if not delta.is_object():
                    return Optional[Self]()
                var delta_type = delta["type"].string_value()
                if delta_type == "text_delta":
                    var text = delta["text"].string_value()
                    return Optional[Self](Self(
                        content=text, finish_reason="", index=0,
                    ))
            except:
                pass
            return Optional[Self]()

        if event == "message_delta":
            try:
                var delta = data["delta"]
                if not delta.is_object():
                    return Optional[Self]()
                var stop_reason = delta["stop_reason"].string_value()
                return Optional[Self](Self(
                    content="",
                    finish_reason=_map_anthropic_stop(stop_reason),
                    index=0,
                ))
            except:
                pass
            return Optional[Self]()

        return Optional[Self]()

    @staticmethod
    def from_openai_sse(data: String) raises -> Optional[Self]:
        """Parse one OpenAI streaming frame (``data:`` payload).

        OpenAI streams one JSON payload per ``data:`` line, e.g.::

            {"id":"...","object":"chat.completion.chunk",
             "choices":[{"index":0,"delta":{"content":"Hello"},
                         "finish_reason":null}]}

        Returns a chunk for a content delta (``delta.content``), for
        the final frame carrying ``finish_reason`` (delta is empty), and
        for frames whose delta carries ``tool_calls`` fragments (the
        call arguments stream split across frames — each frame is a
        separate chunk whose :attr:`tool_calls_delta` holds that frame's
        fragments).  Reasoning models (Qwen3 / DeepSeek-R1 / ...) stream
        their chain of thought in ``delta.reasoning_content`` /
        ``delta.reasoning`` while ``content`` stays empty — those deltas
        are surfaced as content chunks too.  Returns ``None`` for frames
        with none of these (the caller skips the ``[DONE]`` sentinel
        before calling — this method also treats it as ``None``
        defensively).
        """
        if data == "[DONE]":
            return Optional[Self]()

        var content = ""
        var finish = ""
        var tool_calls_delta = ""
        try:
            var val = loads(data)
            if not val.is_object():
                return Optional[Self]()
            if not _object_has(val, "choices"):
                return Optional[Self]()
            var choices = val["choices"]
            if not choices.is_array() or choices.array_count() == 0:
                return Optional[Self]()
            var choice = choices[0].copy()
            if _object_has(choice, "delta"):
                var delta = choice["delta"]
                if delta.is_object():
                    if _object_has(delta, "content"):
                        var cv = delta["content"]
                        if cv.is_string():
                            content = cv.string_value()
                    if content == "":
                        content = _object_string(delta, "reasoning_content")
                        if content == "":
                            content = _object_string(delta, "reasoning")
                    if _object_has(delta, "tool_calls"):
                        var tc = delta["tool_calls"]
                        if tc.is_array() and tc.array_count() > 0:
                            tool_calls_delta = dumps(tc)
            if _object_has(choice, "finish_reason"):
                var fr = choice["finish_reason"]
                if fr.is_string():
                    finish = fr.string_value()
        except e:
            # A malformed frame used to be indistinguishable from the
            # legitimate empty-frame cases (keep-alive padding, [DONE]),
            # so upstream truncation looked like a normal end of stream.
            Python.import_module("sys").stderr.write(
                "nova.llm: dropped malformed SSE frame ("
                + String(e)
                + ")\n"
            )
            return Optional[Self]()

        if content == "" and finish == "" and tool_calls_delta == "":
            return Optional[Self]()
        return Optional[Self](Self(
            content=content,
            finish_reason=finish,
            index=0,
            tool_calls_delta=tool_calls_delta,
        ))
