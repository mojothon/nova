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
from flare.tls import TlsStream
from nova.llm.streaming import OpenAISseSource
from nova.llm.types import StreamChunk
from json.prelude import loads

from nova.llm.provider.wire import _json_escape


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


def _extract_openai_usage(payload: String) raises -> PythonObject:
    """Pull ``model`` / usage tokens out of one OpenAI stream frame.

    OpenAI sends a terminal ``chat.completion.chunk`` whose ``choices``
    is empty but which carries a top-level ``usage`` object.  Returns a
    dict ``{"model","prompt","completion"}`` or an empty dict when the
    frame has no usage (every content frame).
    """
    return Python.evaluate(
        "lambda p: {} if p.strip()[:1] != '{' else"
        " (lambda d: ({'model': str(d.get('model') or ''),"
        " 'prompt': int((d.get('usage') or {}).get('prompt_tokens') or 0),"
        " 'completion': int((d.get('usage') or {}).get('completion_tokens')"
        " or 0)})"
        " if (isinstance(d, dict) and isinstance(d.get('usage'), dict))"
        " else {})"
        "(__import__('json').loads(p))"
    )(payload)


def _extract_anthropic_usage(event: String, payload: String) raises -> PythonObject:
    """Pull usage tokens out of one Anthropic stream frame.

    ``message_start`` reports the prompt's ``usage.input_tokens`` inside
    the embedded ``message`` object; the final ``message_delta`` carries
    the accumulated ``usage.output_tokens`` at the top level.  Returns a
    dict ``{"model","prompt","completion"}`` or empty when irrelevant.
    """
    return Python.evaluate(
        "lambda e, p: (lambda d: ({'model':"
        " str(((d.get('message') or {}).get('model')) or ''),"
        " 'prompt': int((((d.get('message') or {}).get('usage') or {})"
        "              .get('input_tokens')) or 0),"
        " 'completion': int(((d.get('usage') or {})"
        "                   .get('output_tokens')) or 0)})"
        " if (isinstance(d, dict) and ("
        "   (e == 'message_start' and isinstance("
        "      ((d.get('message') or {}).get('usage') or {}), dict)) or"
        "   (e == 'message_delta' and isinstance(d.get('usage'), dict))"
        " )) else {})"
        "(__import__('json').loads(p))"
    )(event, payload)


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
    var build = Python.evaluate(
        "lambda m, p, c: 'data: ' + __import__('json').dumps({"
        "'content': '', 'model': m,"
        " 'usage': {'prompt_tokens': p, 'completion_tokens': c}}) + '\\n\\n'"
    )
    var wire = String(
        build(
            PythonObject(model),
            Python.int(prompt_tokens),
            Python.int(completion_tokens),
        )
    )
    var out = List[UInt8](capacity=wire.byte_length())
    var q = wire.unsafe_ptr()
    for k in range(wire.byte_length()):
        out.append(q[unsafe_offset=k])
    return Optional[List[UInt8]](out^)


struct ContentDeltaSseSource[R: Readable = TlsStream](ChunkSource, Movable):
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
                var has = Int(
                    py=Python.evaluate("lambda d: int(len(d) > 0)")(usg)
                )
                if has == 1:
                    var um = String(usg.get("model"))
                    if um != "":
                        self.u_model = um
                    var pp = Int(py=usg.get("prompt"))
                    if pp > self.u_prompt:
                        self.u_prompt = pp
                    var cc = Int(py=usg.get("completion"))
                    if cc > self.u_completion:
                        self.u_completion = cc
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


struct AnthropicContentDeltaSseSource[R: Readable = TlsStream](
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
        if payload == "":
            return ""
        var getter = Python.evaluate(
            "lambda p: (lambda d: d.get('delta', {}).get('text', '')"
            " if isinstance(d, dict) else '')("
            "__import__('json').loads(p))"
        )
        return String(getter(payload))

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
                var has = Int(
                    py=Python.evaluate("lambda d: int(len(d) > 0)")(usg)
                )
                if has == 1:
                    var um = String(usg.get("model"))
                    if um != "":
                        self.u_model = um
                    var pp = Int(py=usg.get("prompt"))
                    if pp > self.u_prompt:
                        self.u_prompt = pp
                    var cc = Int(py=usg.get("completion"))
                    if cc > self.u_completion:
                        self.u_completion = cc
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
    return Python.evaluate("lambda: {}")()


def _tool_acc_merge(acc: PythonObject, delta_json: String) raises:
    """Merge one frame's ``delta.tool_calls`` fragments into *acc*.

    *delta_json* is the raw ``tool_calls`` array JSON from a single SSE
    frame.  Each fragment may carry ``index``, ``id``, ``type`` and a
    ``function`` with ``name`` / ``arguments``; fields absent from a
    fragment keep the accumulated value and ``arguments`` fragments are
    concatenated in order (OpenAI splits them across frames).
    """
    var discard = Python.evaluate(
        "lambda a, dj: ["
        "  ("
        "    a.setdefault(int(f.get('index', 0)), "
        "       {'id': '', 'type': '', 'name': '', 'arguments': ''}),"
        "    f.get('id') and a[int(f.get('index', 0))].__setitem__('id', f['id']),"
        "    f.get('type') and a[int(f.get('index', 0))].__setitem__('type', f['type']),"
        "    (fn := f.get('function', {})) and fn.get('name') and "
        "      a[int(f.get('index', 0))].__setitem__('name', fn['name']),"
        "    fn.get('arguments') and a[int(f.get('index', 0))].__setitem__("
        "      'arguments', a[int(f.get('index', 0))]['arguments'] + fn['arguments']),"
        "  ) for f in __import__('json').loads(dj)]"
    )(acc, PythonObject(delta_json))
    _ = discard  # suppress unused-result warning


def _tool_acc_serialize(acc: PythonObject) raises -> String:
    """Serialize the accumulated fragments as a complete ``tool_calls`` array.

    Returns the OpenAI ``message.tool_calls`` shape
    ``[{id, type, function: {name, arguments}}]`` ordered by fragment
    index, or ``""`` when nothing was accumulated.
    """
    return String(
        Python.evaluate(
            "lambda a: __import__('json').dumps("
            "[{'id': e['id'], 'type': e['type'], "
            "  'function': {'name': e['name'], 'arguments': e['arguments']}}"
            " for e in (a[k] for k in sorted(a))], "
            "ensure_ascii=False, separators=(',', ':')) if a else ''"
        )(acc)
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
