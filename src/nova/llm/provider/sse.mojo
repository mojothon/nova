"""LLM SSE parsing — OpenAI / Anthropic stream frames → StreamChunk.

Split out of ``provider.mojo`` (architecture debt #4: god-file cleanup)
into the ``nova.llm.provider`` subpackage.  Contains the SSE frame
parsers shared by both providers, the OpenAI tool-call fragment
accumulators, and ``ContentDeltaSseSource`` which re-frames the
incremental upstream download for Nova SSE handlers.
"""

from std.collections import List, Optional
from std.python import Python, PythonObject

from nova.http import Cancel, ChunkSource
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


struct ContentDeltaSseSource(ChunkSource, Movable):
    """Re-frame :class:`~nova.llm.streaming.OpenAISseSource` deltas.

    The upstream frames are OpenAI ``chat.completion.chunk`` JSON
    (``id`` / ``model`` / ``obfuscation`` / ``system_fingerprint`` / ...).
    Clients only consume the incremental text, so every frame is rewritten
    to ``data: {"content":"<delta>"}`` and frames with no content — the
    leading role announcement, the usage trailer, the ``[DONE]`` sentinel
    — are dropped entirely.

    The delta is JSON-escaped (``_json_escape``), so embedded newlines and
    quotes cannot corrupt the SSE frame boundary; the client ``JSON.parse``
    s the payload to recover the exact text.
    """

    var inner: OpenAISseSource

    def __init__(out self, var inner: OpenAISseSource):
        self.inner = inner^

    def next(mut self, cancel: Cancel) raises -> Optional[List[UInt8]]:
        while True:
            var frame = self.inner.next(cancel)
            if not frame:
                return Optional[List[UInt8]]()
            var parsed = StreamChunk.from_openai_sse(
                _sse_data_payload(frame.value())
            )
            if not parsed:
                continue
            var content = parsed.value().content
            if content == "":
                continue
            var wire = (
                String("data: {\"content\":\"")
                + _json_escape(content)
                + String("\"}\n\n")
            )
            var out = List[UInt8](capacity=wire.byte_length())
            var p = wire.unsafe_ptr()
            for k in range(wire.byte_length()):
                out.append(p[unsafe_offset=k])
            return Optional[List[UInt8]](out^)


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
