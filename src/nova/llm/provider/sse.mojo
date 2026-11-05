"""LLM SSE parsing — OpenAI / Anthropic stream frames → StreamChunk.

Split out of ``provider.mojo`` (architecture debt #4: god-file cleanup)
into the ``nova.llm.provider`` subpackage.  Contains the SSE frame
parsers shared by both providers, the OpenAI tool-call fragment
accumulators, and the re-framing sources that turn an incremental
upstream download into Nova SSE events.

All re-framing sources are generic over the transport
(:trait:`flare.io.buf_reader.Readable`) so the TLS
(``HttpClient.post_streaming``) and cleartext
(``HttpClient.post_streaming_clear``) downloads share one implementation.
"""

from std.collections import List, Optional
from std.python import Python, PythonObject

from nova.http import Cancel, ChunkSource
from flare.io.buf_reader import Readable
from flare.http._client.client_stream import ClientStream  # TODO(flare 0.4.2): 改从 flare.http 公开导入
from nova.llm.streaming import OpenAISseSource
from nova.llm.types import StreamChunk, _object_has, _object_string
from json.prelude import loads, Value

from nova.llm.provider.wire import _json_escape, _str_to_bytes


def _sse_data_payload(frame: List[UInt8]) -> String:
    """Extract the ``data:`` payload from a single SSE frame.

    A frame includes its trailing blank line and may use ``\r\n`` line
    endings.  OpenAI sends one JSON object per frame, so only the first
    ``data:`` line is considered.
    """
    var text = String(unsafe_from_utf8=Span[UInt8, _](frame))
    var lines = text.split("\n")
    for i in range(len(lines)):
        var raw = String(lines[i])
        var line = raw
        if raw.endswith("\r"):
            line = String(raw[byte=0:raw.byte_length() - 1])
        if line.startswith("data:"):
            var payload = String(line[byte=5:])
            if payload.startswith(" "):
                payload = String(payload[byte=1:]).copy().copy()
            return payload^
    return String("")


def _sse_frame_fields(frame: List[UInt8]) -> Tuple[String, String]:
    """Split a frame into its ``event:`` name and ``data:`` payload.

    Anthropic frames carry an ``event:`` line followed by a ``data:``
    JSON line.  ``\r`` line endings and the leading space after the
    colon are handled; missing fields come back empty.
    """
    var event = String("")
    var payload = String("")
    var text = String(unsafe_from_utf8=Span[UInt8, _](frame))
    var lines = text.split("\n")
    for i in range(len(lines)):
        var raw = String(lines[i])
        var line = raw
        if raw.endswith("\r"):
            line = String(raw[byte=0:raw.byte_length() - 1])
        if line.startswith("event:"):
            event = String(line[byte=6:])
            if event.startswith(" "):
                event = String(event[byte=1:]).copy().copy()
        elif line.startswith("data:"):
            payload = String(line[byte=5:])
            if payload.startswith(" "):
                payload = String(payload[byte=1:]).copy().copy()
    return event^, payload^


def _delta_wire(content: String) -> List[UInt8]:
    """Encode one content delta as a compact ``data:`` SSE event.

    The payload is ``{"content":"<escaped>"}`` so a client can
    ``JSON.parse`` it to recover the exact text; embedded newlines and
    quotes cannot corrupt the frame boundary because ``_json_escape``
    escapes them first.
    """
    var wire = (
        String("data: {\"content\":\"")
        + _json_escape(content)
        + String("\"}\n\n")
    )
    var out = List[UInt8](capacity=wire.byte_length())
    var p = wire.unsafe_ptr()
    for k in range(wire.byte_length()):
        out.append(p[unsafe_offset=k])
    return out^


struct _FrameUsage(Copyable, Movable):
    """Usage counters read off one upstream stream frame.

    ``present`` tells "this frame reports usage" apart from "it does not"
    — which is every content frame. That is the question the callers used
    to ask of a returned Python dict, at the price of a compiled lambda
    *per frame* to phrase it.

    Args:
        present: True when the frame actually reported usage.
        model: Upstream model name, ``""`` when absent.
        prompt: Prompt tokens — 0 when absent.
        completion: Completion tokens — 0 when absent.
    """
    var present: Bool
    var model: String
    var prompt: Int
    var completion: Int

    def __init__(
        out self,
        present: Bool = False,
        model: String = "",
        prompt: Int = 0,
        completion: Int = 0,
    ) raises:
        self.present = present
        self.model = model
        self.prompt = prompt
        self.completion = completion


def _frame_int(obj: Value, key: String) raises -> Int:
    """``int(obj[key] or 0)`` — 0 when absent, null, or not a number.

    Same ``try`` shape as ``_object_string``: whatever the value turns out
    to be, a surprise of any kind reads as "no count reported".
    """
    try:
        if _object_has(obj, key):
            return Int(obj[key].int_value())
    except:
        pass
    return 0


def _extract_openai_usage(payload: String) raises -> _FrameUsage:
    """Pull ``model`` / usage tokens out of one OpenAI stream frame.

    OpenAI sends a terminal ``chat.completion.chunk`` whose ``choices``
    is empty but which carries a top-level ``usage`` object.  Frames
    without usage — every content frame — come back ``present=False``.

    Runs **once per stream frame**, so it stays in Mojo: one JSON parse
    plus value reads, where it used to compile a nested closure and hand
    the frame to Python's ``json.loads`` (measured at ~82 µs a frame).
    """
    # Sentinels and comment frames can reach here ahead of the caller's
    # own ``[DONE]`` check — leave before paying for a parse.
    if not payload.strip().startswith("{"):
        return _FrameUsage()
    var val = loads(payload)
    if not val.is_object():
        return _FrameUsage()
    if not _object_has(val, "usage"):
        return _FrameUsage()
    var usage = val["usage"]
    if not usage.is_object():
        return _FrameUsage()
    return _FrameUsage(
        present=True,
        model=_object_string(val, "model"),
        prompt=_frame_int(usage, "prompt_tokens"),
        completion=_frame_int(usage, "completion_tokens"),
    )


def _extract_anthropic_usage(event: String, payload: String) raises -> _FrameUsage:
    """Pull usage tokens out of one Anthropic stream frame.

    ``message_start`` reports the prompt's ``usage.input_tokens`` inside
    the embedded ``message`` object; the final ``message_delta`` carries
    the accumulated ``usage.output_tokens`` at the top level.  Any other
    event — every content frame among them — comes back ``present=False``.
    """
    if event != "message_start" and event != "message_delta":
        return _FrameUsage()
    if not payload.strip().startswith("{"):
        return _FrameUsage()
    var val = loads(payload)
    if not val.is_object():
        return _FrameUsage()
    # A ``message_delta`` only matters when it actually carries usage; a
    # ``message_start`` always counts, its counters may simply be absent.
    if event == "message_delta" and not (
        _object_has(val, "usage") and val["usage"].is_object()
    ):
        return _FrameUsage()

    var model = String("")
    var prompt = 0
    if event == "message_start" and _object_has(val, "message"):
        var msg = val["message"]
        # The dict-based version raised out of here on a non-object
        # ``message``. Reading past it instead is the more useful answer:
        # Anthropic always sends an object, and a malformed frame is not
        # worth killing the stream over.
        if msg.is_object():
            model = _object_string(msg, "model")
            if _object_has(msg, "usage"):
                prompt = _frame_int(msg["usage"], "input_tokens")
    var completion = 0
    if _object_has(val, "usage"):
        completion = _frame_int(val["usage"], "output_tokens")
    return _FrameUsage(
        present=True, model=model, prompt=prompt, completion=completion,
    )


def _usage_wire(
    model: String, prompt_tokens: Int, completion_tokens: Int
) raises -> Optional[List[UInt8]]:
    """A terminal ``data:`` frame carrying upstream usage, if any.

    Payload shape: ``{"content":"","model":..,"usage":{"prompt_tokens":..,
    "completion_tokens":..}}``.  Emitted once after the last content
    delta, only when a usage-capturing source was requested and the
    upstream actually reported tokens / a model.
    """
    if model == "" and prompt_tokens == 0 and completion_tokens == 0:
        return Optional[List[UInt8]]()
    # The shape is fixed and short, so it is assembled here rather than
    # handed to ``json.dumps`` — same reasoning as ``_delta_wire``.
    # Numbers need no escaping; only the model name might.
    var wire = (
        String("data: {\"content\":\"\",\"model\":\"")
        + _json_escape(model)
        + String("\",\"usage\":{\"prompt_tokens\":")
        + String(prompt_tokens)
        + String(",\"completion_tokens\":")
        + String(completion_tokens)
        + String("}}\n\n")
    )
    return Optional[List[UInt8]](_str_to_bytes(wire))


struct ContentDeltaSseSource[R: Readable = ClientStream](ChunkSource, Movable):
    """Re-frame OpenAI ``chat.completion.chunk`` deltas.

    The upstream frames are OpenAI ``chat.completion.chunk`` JSON
    (``id`` / ``model`` / ``obfuscation`` / ``system_fingerprint`` / ...).
    Clients only consume the incremental text, so every frame is rewritten
    to ``data: {"content":"<delta>"}`` and frames with no content — the
    leading role announcement, the usage trailer, the ``[DONE]`` sentinel
    — are dropped entirely.  With ``want_usage`` set the usage trailer is
    collected instead of dropped and relayed as one terminal
    ``data: {"content":"","model":..,"usage":{..}}`` frame.
    """

    var inner: OpenAISseSource[Self.R]
    var want_usage: Bool
    var u_model: String
    var u_prompt: Int
    var u_completion: Int
    var u_emitted: Bool

    def __init__(
        out self,
        var inner: OpenAISseSource[Self.R],
        want_usage: Bool = False,
    ):
        self.inner = inner^
        self.want_usage = want_usage
        self.u_model = String("")
        self.u_prompt = 0
        self.u_completion = 0
        self.u_emitted = False

    def next(mut self, cancel: Cancel) raises -> Optional[List[UInt8]]:
        while True:
            var frame = self.inner.next(cancel)
            if not frame:
                break
            var payload = _sse_data_payload(frame.value())
            # ``data: [DONE]`` 是上游的显式结束哨兵:必须就地收尾,否则
            # keep-alive 的上游连接会让读操作一直阻塞到读超时(流卡住、
            # 调用方拿不到 EOS,无法回填/落库)。
            if payload.strip() == "[DONE]":
                break
            if self.want_usage:
                var usg = _extract_openai_usage(payload)
                if usg.present:
                    if usg.model != "":
                        self.u_model = usg.model
                    if usg.prompt > self.u_prompt:
                        self.u_prompt = usg.prompt
                    if usg.completion > self.u_completion:
                        self.u_completion = usg.completion
            var parsed = StreamChunk.from_openai_sse(payload)
            if not parsed:
                continue
            var content = parsed.value().content
            if content == "":
                continue
            return Optional[List[UInt8]](_delta_wire(content))
        if self.want_usage and not self.u_emitted:
            self.u_emitted = True
            return _usage_wire(self.u_model, self.u_prompt, self.u_completion)
        return Optional[List[UInt8]]()


def _anthropic_delta_text(payload: String) raises -> String:
    """``delta.text`` of an Anthropic event payload (``""`` when absent).

    **Every** ``content_block_delta`` frame passes through here, so it
    parses with nova's own JSON reader and pulls the value out directly
    instead of asking Python to compile a getter and run ``json.loads``.
    Non-object payloads and absent fields all read as "no text", which the
    caller already treats as "skip this frame".
    """
    if payload == "":
        return ""
    var val = loads(payload)
    if not val.is_object():
        return ""
    if not _object_has(val, "delta"):
        return ""
    return _object_string(val["delta"], "text")


struct AnthropicContentDeltaSseSource[R: Readable = ClientStream](
    ChunkSource, Movable
):
    """Re-frame Anthropic ``content_block_delta`` events.

    Anthropic streams named SSE events (``event: content_block_delta``
    with a JSON ``data:`` body).  Only text deltas are forwarded — the
    message-start / ping / stop events carry no reply text and are
    dropped.  With ``want_usage`` set, usage from ``message_start`` /
    ``message_delta`` is collected and relayed as one terminal
    ``data: {"content":"","model":..,"usage":{..}}`` frame.
    """

    var inner: OpenAISseSource[Self.R]
    var want_usage: Bool
    var u_model: String
    var u_prompt: Int
    var u_completion: Int
    var u_emitted: Bool

    def __init__(
        out self,
        var inner: OpenAISseSource[Self.R],
        want_usage: Bool = False,
    ):
        self.inner = inner^
        self.want_usage = want_usage
        self.u_model = String("")
        self.u_prompt = 0
        self.u_completion = 0
        self.u_emitted = False

    def _text_of(self, payload: String) raises -> String:
        """The ``delta.text`` of an Anthropic event payload (else "")."""
        return _anthropic_delta_text(payload)

    def next(mut self, cancel: Cancel) raises -> Optional[List[UInt8]]:
        while True:
            var frame = self.inner.next(cancel)
            if not frame:
                break
            var fields = _sse_frame_fields(frame.value())
            var event = fields[0]
            var payload = fields[1]
            # ``message_stop`` 是 Anthropic 的显式结束事件:就地收尾,
            # 不要再去读下一帧(keep-alive 上游会阻塞到读超时)。
            if event == "message_stop":
                break
            if self.want_usage:
                var usg = _extract_anthropic_usage(event, payload)
                if usg.present:
                    if usg.model != "":
                        self.u_model = usg.model
                    if usg.prompt > self.u_prompt:
                        self.u_prompt = usg.prompt
                    if usg.completion > self.u_completion:
                        self.u_completion = usg.completion
            if event != "content_block_delta":
                continue
            var content = self._text_of(payload)
            if content == "":
                continue
            return Optional[List[UInt8]](_delta_wire(content))
        if self.want_usage and not self.u_emitted:
            self.u_emitted = True
            return _usage_wire(self.u_model, self.u_prompt, self.u_completion)
        return Optional[List[UInt8]]()


def _parse_anthropic_sse(text: String) raises -> List[StreamChunk]:
    """Parse an Anthropic SSE stream body into ``StreamChunk`` values.

    Anthropic streams one SSE frame per event, each with an ``event:``
    line and a JSON ``data:`` line, frames separated by a blank line
    (``\\n\\n`` or ``\\r\\n\\r\\n``).  Non-content frames
    (``message_start``, ``ping``, etc.) yield no chunk.
    """
    var chunks = List[StreamChunk]()
    var lines = text.split("\n")
    var cur_event = ""
    var cur_data = ""
    var n = len(lines)
    for i in range(n):
        var raw: String = String(lines[i])
        var line = raw
        if raw.endswith("\r"):
            line = String(raw[byte = 0:raw.byte_length() - 1])
        if line == "":
            if cur_data != "":
                var val = loads(cur_data)
                var parsed = StreamChunk.from_anthropic_sse(cur_event, val)
                if parsed:
                    chunks.append(parsed.value().copy())
            cur_event = ""
            cur_data = ""
        elif line.startswith("event:"):
            cur_event = String(line[byte = 6:])
            if cur_event.startswith(" "):
                var stripped = String(cur_event[byte = 1:])
                cur_event = stripped^
        elif line.startswith("data:"):
            var payload = String(line[byte = 5:])
            if payload.startswith(" "):
                payload = String(payload[byte = 1:]).copy().copy()
            if cur_data != "":
                cur_data += "\n"
            cur_data += payload
    # Flush a trailing frame without a final blank line.
    if cur_data != "":
        var val = loads(cur_data)
        var parsed = StreamChunk.from_anthropic_sse(cur_event, val)
        if parsed:
            chunks.append(parsed.value().copy())
    return chunks^


def _tool_acc_new() raises -> PythonObject:
    """A fresh accumulator dict for streaming tool-call fragments.

    Indexed by the OpenAI fragment ``index``; each entry keeps the
    merged ``id`` / ``type`` / ``name`` and the concatenated
    ``arguments`` string.
    """
    return Python.dict()


def _tool_acc_merge(acc: PythonObject, delta_json: String) raises:
    """Merge one frame's ``delta.tool_calls`` fragments into *acc*.

    *delta_json* is the raw ``tool_calls`` array JSON from a single SSE
    frame.  Each fragment may carry ``index``, ``id``, ``type`` and a
    ``function`` with ``name`` / ``arguments``; fields absent from a
    fragment keep the accumulated value and ``arguments`` fragments are
    concatenated in order (OpenAI splits them across frames).
    """
    # The comprehension's value was discarded — the whole point was the
    # mutation of *acc* — so this is a plain loop over the parsed frames.
    var b = Python.import_module("builtins")
    var frames = Python.import_module("json").loads(PythonObject(delta_json))
    for i in range(len(frames)):
        var f = frames[i]
        var idx = Python.int(f.get(PythonObject("index"), PythonObject(0)))
        if Int(py=Python.int(acc.__contains__(idx))) == 0:
            var blank = Python.dict()
            _ = blank.__setitem__(PythonObject("id"), value=PythonObject(""))
            _ = blank.__setitem__(PythonObject("type"), value=PythonObject(""))
            _ = blank.__setitem__(PythonObject("name"), value=PythonObject(""))
            _ = blank.__setitem__(
                PythonObject("arguments"), value=PythonObject("")
            )
            _ = acc.__setitem__(idx, value=blank)
        var e = acc.__getitem__(idx)
        # ``f.get(k) and <set>``: only overwrite when the fragment
        # actually carries a truthy value.
        var fid = f.get(PythonObject("id"))
        if Int(py=Python.int(b.bool(fid))) == 1:
            _ = e.__setitem__(PythonObject("id"), value=fid)
        var ftype = f.get(PythonObject("type"))
        if Int(py=Python.int(b.bool(ftype))) == 1:
            _ = e.__setitem__(PythonObject("type"), value=ftype)
        var func = f.get(PythonObject("function"), Python.dict())
        var fname = func.get(PythonObject("name"))
        if Int(py=Python.int(b.bool(fname))) == 1:
            _ = e.__setitem__(PythonObject("name"), value=fname)
        var fargs = func.get(PythonObject("arguments"))
        if Int(py=Python.int(b.bool(fargs))) == 1:
            var prev = e.__getitem__(PythonObject("arguments"))
            _ = e.__setitem__(PythonObject("arguments"), value=prev + fargs)


def _tool_acc_serialize(acc: PythonObject) raises -> String:
    """Serialize the accumulated fragments as a complete ``tool_calls`` array.

    Returns the OpenAI ``message.tool_calls`` shape
    ``[{id, type, function: {name, arguments}}]`` ordered by fragment
    index, or ``""`` when nothing was accumulated.
    """
    if Int(py=Python.int(acc.__len__())) == 0:
        return String("")
    var b = Python.import_module("builtins")
    var keys = b.sorted(acc)
    var out = Python.list()
    for i in range(len(keys)):
        var e = acc.__getitem__(keys[i])
        var function = Python.dict()
        _ = function.__setitem__(
            PythonObject("name"), value=e.__getitem__(PythonObject("name"))
        )
        _ = function.__setitem__(
            PythonObject("arguments"),
            value=e.__getitem__(PythonObject("arguments")),
        )
        var entry = Python.dict()
        _ = entry.__setitem__(
            PythonObject("id"), value=e.__getitem__(PythonObject("id"))
        )
        _ = entry.__setitem__(
            PythonObject("type"), value=e.__getitem__(PythonObject("type"))
        )
        _ = entry.__setitem__(PythonObject("function"), value=function)
        _ = out.append(entry)
    var seps = Python.list()
    _ = seps.append(PythonObject(","))
    _ = seps.append(PythonObject(":"))
    return String(
        Python.import_module("json").dumps(
            out, ensure_ascii=PythonObject(False), separators=b.tuple(seps)
        )
    )


def _parse_openai_sse(text: String) raises -> List[StreamChunk]:
    """Parse an OpenAI SSE stream body into ``StreamChunk`` values.

    OpenAI streams one JSON payload per ``data:`` line, frames separated
    by a blank line.  The terminal ``data: [DONE]`` sentinel and frames
    with neither content, finish reason nor tool-call fragments (e.g.
    the leading role announcement) are skipped by
    :meth:`StreamChunk.from_openai_sse`.

    Streaming tool calls are reassembled: each frame's
    :attr:`StreamChunk.tool_calls_delta` fragments are merged into an
    accumulator and the complete array JSON is attached to the final
    chunk's :attr:`StreamChunk.tool_calls_json` (which is otherwise
    empty).  A pure tool-call stream therefore yields chunks with empty
    ``content`` but a populated ``tool_calls_json`` on the last one.
    """
    var chunks = List[StreamChunk]()
    var acc = _tool_acc_new()
    var lines = text.split("\n")
    var cur_data = ""
    var n = len(lines)
    for i in range(n):
        var raw: String = String(lines[i])
        var line = raw
        if raw.endswith("\r"):
            line = String(raw[byte = 0:raw.byte_length() - 1])
        if line == "":
            if cur_data != "":
                var parsed = StreamChunk.from_openai_sse(cur_data)
                if parsed:
                    var p = parsed.value().copy()
                    if p.tool_calls_delta != "":
                        _tool_acc_merge(acc, p.tool_calls_delta)
                    chunks.append(p^)
            cur_data = ""
        elif line.startswith("data:"):
            var payload = String(line[byte = 5:])
            if payload.startswith(" "):
                payload = String(payload[byte = 1:]).copy().copy()
            if cur_data != "":
                cur_data += "\n"
            cur_data += payload
    # Flush a trailing frame without a final blank line.
    if cur_data != "":
        var parsed = StreamChunk.from_openai_sse(cur_data)
        if parsed:
            var p = parsed.value().copy()
            if p.tool_calls_delta != "":
                _tool_acc_merge(acc, p.tool_calls_delta)
            chunks.append(p^)
    # Attach the reassembled tool_calls array to the final chunk.
    var merged = _tool_acc_serialize(acc)
    if merged != "" and len(chunks) > 0:
        var last_idx = len(chunks) - 1
        var last = chunks[last_idx].copy()
        chunks[last_idx] = StreamChunk(
            content=last.content,
            finish_reason=last.finish_reason,
            index=last.index,
            tool_calls_delta=last.tool_calls_delta,
            tool_calls_json=merged,
        )
    return chunks^
