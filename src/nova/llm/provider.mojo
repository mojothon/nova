"""LLM Provider abstraction — unified interface for OpenAI / Anthropic / etc.

Both built-in providers talk to their APIs natively with Flare's
``HttpClient`` (no third-party Python SDK — ``openai`` and Anthropic
wire formats are mapped by hand).  Streaming results are wrapped as
``SseChannel`` events for seamless Nova HTTP integration.

Quick start::

    from nova.llm import OpenAIProvider, Message, ChatRequest

    var client = OpenAIProvider(api_key="sk-...")
    var msgs = List[Message]()
    msgs.append(Message.user("Hello"))
    var req = ChatRequest(model="gpt-4o", messages=msgs)

    # Non-streaming
    var resp = client.chat(req)
    print(resp.content)

    # Streaming via SseChannel (for Nova SSE handler)
    var app = Nova()
    @parameter
    def stream_handler(req: NovaRequest) raises -> Response:
        var ch = client.chat_stream(req["chat_request"])
        return stream_sse_response(ch^)
"""

from std.collections import List, Optional
from std.python import Python, PythonObject
from std.os import getenv

from flare.http.client import HttpClient
from flare.http.request import Request, Method
from flare.http.response import Response
from flare.http.headers import HeaderMap
from flare.http import Cancel, ChunkSource
from flare.http.sse import stream_response
from json.prelude import loads, Value

from nova.http.sse import SseChannel, SseEvent
from nova.llm.structured import render_response_format, extract_schema
from nova.llm.streaming import OpenAISseSource
from nova.llm.types import Message, ChatRequest, ChatResponse, StreamChunk


# ══════════════════════════════════════════════════════════════════════════════
# OpenAIProvider
# ══════════════════════════════════════════════════════════════════════════════


struct OpenAIProvider(Movable):
    """OpenAI-compatible chat completion provider via native HTTP.

    Talks to ``/chat/completions`` directly with Flare's
    :class:`~flare.http.client.HttpClient` — no Python ``openai`` SDK
    (mirroring :class:`AnthropicProvider`).  Any OpenAI-API-compatible
    endpoint works: OpenAI, Azure OpenAI, Ollama, vLLM, LM Studio, local
    proxies (pass ``base_url``).

    Message mapping (neutral ``ChatRequest`` → OpenAI wire):

    - ``system`` stays an ordinary ``system`` message (OpenAI supports
      the role natively; no hoisting needed).
    - ``tool`` messages carry ``tool_call_id``; assistant messages with
      pre-serialized ``tool_calls`` pass the JSON through verbatim.
    - ``name`` is preserved when present.

    Streaming: the SSE stream is parsed natively — each ``choices[0].
    delta.content`` becomes a :class:`StreamChunk` and the frame with a
    non-empty ``finish_reason`` carries the stop reason.  The
    ``[DONE]`` sentinel is skipped.

    Args:
        api_key: API key (sent as ``Authorization: Bearer``).  Reads
                 ``OPENAI_API_KEY`` env var when ``""``.
        base_url: Base URL of the OpenAI-compatible server (default
                  ``https://api.openai.com/v1``).
        default_model: Model used when the request leaves it blank.
        timeout_ms: Client connect + read timeout in milliseconds.
    """
    var _http: HttpClient
    var api_key: String
    var default_model: String
    var base_url: String

    def __init__(
        out self,
        api_key: String = "",
        base_url: String = "https://api.openai.com/v1",
        default_model: String = "gpt-4o",
        timeout_ms: Int = 60_000,
    ):
        var key = api_key
        if key == "":
            key = getenv("OPENAI_API_KEY", "")
        self.api_key = key
        self.default_model = default_model
        self.base_url = base_url
        self._http = HttpClient(base_url=base_url, timeout_ms=timeout_ms)

    # ── payload mapping ──────────────────────────────────────────────────

    @staticmethod
    def build_payload(
        request: ChatRequest,
        default_model: String,
        stream: Bool,
    ) raises -> String:
        """Build the OpenAI ``chat/completions`` request JSON.

        Public so unit tests can assert the mapping directly.

        Args:
            request: Neutral chat request.
            default_model: Model to use when ``request.model`` is blank.
            stream: Whether to request an SSE streamed response.

        Returns:
            The JSON request body string.
        """
        var model = request.model if request.model != "" else default_model

        var msg_parts = List[String]()
        for i in range(len(request.messages)):
            var m = request.messages[i].copy()
            var part = '{"role":"' + m.role + '"'
            if m.role == "tool":
                part += (
                    ',"tool_call_id":"' + _json_escape(m.tool_call_id) + '"'
                )
            part += ',"content":"' + _json_escape(m.content) + '"'
            if m.name != "":
                part += ',"name":"' + _json_escape(m.name) + '"'
            if m.tool_calls != "":
                part += ',"tool_calls":' + m.tool_calls
            part += "}"
            msg_parts.append(part)

        var msgs_json = ""
        for i in range(len(msg_parts)):
            if i > 0:
                msgs_json += ","
            msgs_json += msg_parts[i]

        var temp_str = String(
            py=Python.evaluate("lambda f: str(f)")(PythonObject(request.temperature))
        )
        var out = '{"model":"' + _json_escape(model) + '"'
        out += ',"temperature":' + temp_str
        out += ',"max_tokens":' + String(request.max_tokens)
        out += ',"messages":[' + msgs_json + "]"
        if request.tools != "":
            out += ',"tools":' + request.tools
        if request.response_format != "":
            out += (
                ',"response_format":'
                + render_response_format(request.response_format)
            )
        out += ',"stream":' + ("true" if stream else "false")
        out += "}"
        return out^

    # ── wire helpers ─────────────────────────────────────────────────────

    def _post(self, body: String) raises -> Response:
        """POST a JSON payload to ``<base_url>/chat/completions``.

        ``HttpClient.send`` does not resolve relative URLs, so the full
        path is built here.  The ``Authorization: Bearer`` header is only
        sent when a key is configured (fine for local servers).
        """
        var url = self.base_url
        if url.endswith("/"):
            url = String(url[byte = 0:url.byte_length() - 1]).copy().copy()
        url += "/chat/completions"
        var req = Request(method=Method.POST, url=url)
        req.headers.set("Content-Type", "application/json")
        req.headers.set("Accept", "application/json, text/event-stream")
        if self.api_key != "":
            req.headers.set("Authorization", "Bearer " + self.api_key)
        req.body = _str_to_bytes(body)
        return self._http.send(req^)

    # ── non-streaming chat ───────────────────────────────────────────────

    def chat(self, request: ChatRequest) raises -> ChatResponse:
        """Send a non-streaming chat request and return the full response.

        Args:
            request: ``ChatRequest`` (stream flag is ignored; forced off).

        Returns:
            ``ChatResponse`` with content, model, finish reason and usage.

        Raises:
            Error: On HTTP failure or non-2xx status.
        """
        var body = Self.build_payload(request, self.default_model, False)
        var resp = self._post(body)
        if not resp.ok():
            raise Error(
                "OpenAI HTTP " + String(resp.status) + ": " + resp.text()
            )
        return ChatResponse.from_openai_json(resp.json())

    # ── streaming chat ───────────────────────────────────────────────────

    def chat_stream(self, request: ChatRequest) raises -> List[StreamChunk]:
        """Collect all OpenAI streamed deltas into a list.

        Args:
            request: ``ChatRequest`` (stream flag is ignored; forced on).

        Returns:
            ``List[StreamChunk]`` — one chunk per content delta, with a
            final chunk carrying the finish reason.
        """
        var body = Self.build_payload(request, self.default_model, True)
        var resp = self._post(body)
        if not resp.ok():
            raise Error(
                "OpenAI HTTP " + String(resp.status) + ": " + resp.text()
            )
        return _parse_openai_sse(resp.text())

    def chat_to_sse(self, request: ChatRequest) raises -> SseChannel:
        """Stream the OpenAI reply as Nova SSE events.

        Returns an open ``SseChannel`` with content deltas pushed as
        ``SseEvent.message(delta)`` (already closed — no caller
        bookkeeping needed).

        Args:
            request: ``ChatRequest`` (stream is forced on).

        Returns:
            A closed ``SseChannel`` holding all text deltas.
        """
        var ch = SseChannel()
        var chunks = self.chat_stream(request)
        for i in range(len(chunks)):
            if chunks[i].content != "":
                ch.push(SseEvent.message(chunks[i].content))
        ch.close()
        return ch^

    def chat_to_sse_stream(self, request: ChatRequest) raises -> Response:
        """Stream the OpenAI reply as Nova SSE **as it is produced**.

        Unlike :meth:`chat_to_sse` (which collects the whole upstream
        stream and then forwards it in one burst), this hands the
        reactor a :class:`ContentDeltaSseSource`: each writable edge
        pulls one SSE frame straight off the incremental upstream
        download, so the client sees a typewriter effect.

        Every upstream ``chat.completion.chunk`` is re-framed into a
        compact ``data: {"content":"<delta>"}`` event — the raw chunk
        metadata (``id``, ``model``, ``obfuscation``,
        ``system_fingerprint``, ...) is dropped, and frames with no
        content (the leading role announcement, usage, the ``[DONE]``
        sentinel) are skipped.

        The upstream connection is TLS HTTP/1.1 with a 60s read bound
        (``SO_RCVTIMEO``) — a stalled model surfaces as an error instead
        of blocking the reactor forever. Note the reactor is
        single-threaded: while ``next()`` waits on the upstream socket,
        other connections are not served.

        Args:
            request: ``ChatRequest`` (stream is forced on).

        Returns:
            A streaming ``Response`` (``text/event-stream``) whose body
            ends when the upstream stream does.
        """
        var body = Self.build_payload(request, self.default_model, True)
        var url = self.base_url
        if url.endswith("/"):
            var trimmed = String(url[byte=0:url.byte_length() - 1])
            url = trimmed^
        url += "/chat/completions"
        var hm = HeaderMap()
        if self.api_key.byte_length() > 0:
            hm.set("Authorization", "Bearer " + self.api_key)
        var dl = self._http.post_streaming(url, body, hm)
        if dl.status < 200 or dl.status >= 300:
            raise Error(
                "OpenAI HTTP " + String(dl.status) + ": streaming rejected"
            )
        var resp = stream_response(
            ContentDeltaSseSource(OpenAISseSource(dl^))
        )
        resp.headers.set("Content-Type", "text/event-stream")
        resp.headers.set("Cache-Control", "no-cache")
        resp.headers.set("X-Accel-Buffering", "no")
        return resp^


# ══════════════════════════════════════════════════════════════════════════════
# OpenAI chunk -> content-delta re-framing
# ══════════════════════════════════════════════════════════════════════════════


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


# ══════════════════════════════════════════════════════════════════════════════
# Anthropic wire helpers
# ══════════════════════════════════════════════════════════════════════════════


def _json_escape(s: String) -> String:
    """Escape ``s`` for inclusion inside a JSON string literal.

    Returns the escaped body **without** the surrounding double quotes —
    callers wrap in ``"..."``.  Mirrors
    ``flare.http.structured_logger._json_escape``.
    """
    var n = s.byte_length()
    if n == 0:
        return String("")
    var out = String(capacity=n + 8)
    var p = s.unsafe_ptr()
    var hex_chars = String("0123456789abcdef")
    var hp = hex_chars.unsafe_ptr()
    # Plain bytes are copied in verbatim runs; only the escape set below
    # splits a run.  Every split point is an ASCII byte, so run boundaries
    # always fall on codepoint boundaries and multi-byte UTF-8 characters
    # survive untouched (chr(b) per byte would map 0xE7 to code point U+00E7
    # and re-encode on output as C3 A7 -- the double-encoding bug).
    var run_start = 0
    for i in range(n):
        var b = Int(p[unsafe_offset=i])
        if b == ord('"') or b == ord("\\") or b < 0x20:
            if run_start < i:
                out += s[byte = run_start:i]
            if b == ord('"'):
                out += '\\"'
            elif b == ord("\\"):
                out += "\\\\"
            elif b == 0x08:
                out += "\\b"
            elif b == 0x09:
                out += "\\t"
            elif b == 0x0A:
                out += "\\n"
            elif b == 0x0C:
                out += "\\f"
            elif b == 0x0D:
                out += "\\r"
            else:
                out += "\\u00"
                out += chr(Int(hp[unsafe_offset=(b >> 4) & 0xF]))
                out += chr(Int(hp[unsafe_offset=b & 0xF]))
            run_start = i + 1
    if run_start < n:
        out += s[byte = run_start:n]
    return out^


def _str_to_bytes(s: String) -> List[UInt8]:
    """Convert a String to raw UTF-8 bytes for a request body."""
    return List[UInt8](s.as_bytes())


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


# ══════════════════════════════════════════════════════════════════════════════
# AnthropicProvider
# ══════════════════════════════════════════════════════════════════════════════


struct AnthropicProvider(Movable):
    """Anthropic Messages API provider via native HTTP (no Python SDK).

    Unlike :class:`OpenAIProvider` (which wraps the Python ``openai``
    SDK), this provider talks to the Anthropic Messages API directly
    with Flare's :class:`~flare.http.client.HttpClient`, so it needs no
    third-party package and stays verifiable in an offline CI.  Every
    request sets the ``x-api-key`` and ``anthropic-version`` headers;
    the key is read from the ``ANTHROPIC_API_KEY`` env var when not
    passed explicitly.

    Message format mapping (neutral ``ChatRequest`` → Anthropic wire):

    - ``system`` messages are hoisted into the top-level ``system``
      field (multiple ones are joined with a blank line).
    - ``tool`` messages fold into a ``user`` turn with a
      ``[tool_result <id>]`` content prefix (Anthropic models tool
      results as user turns).
    - ``name`` fields are dropped (Anthropic has no ``name`` param).

    Streaming (SSE) is parsed natively: each ``content_block_delta``
    text delta becomes a :class:`StreamChunk` and the final
    ``message_delta`` carries the mapped stop reason.

    Args:
        api_key: Anthropic API key.  Reads ``ANTHROPIC_API_KEY`` env var
                 when ``""``.
        base_url: API base URL (default ``https://api.anthropic.com``).
        default_model: Model used when the request leaves it blank.
        api_version: Value for the ``anthropic-version`` header.
        timeout_ms: Client connect + read timeout in milliseconds.
    """
    var _http: HttpClient
    var api_key: String
    var default_model: String
    var api_version: String
    var base_url: String

    def __init__(
        out self,
        api_key: String = "",
        base_url: String = "https://api.anthropic.com",
        default_model: String = "claude-sonnet-4",
        api_version: String = "2023-06-01",
        timeout_ms: Int = 60_000,
    ):
        var key = api_key
        if key == "":
            key = getenv("ANTHROPIC_API_KEY", "")
        self.api_key = key
        self.default_model = default_model
        self.api_version = api_version
        self.base_url = base_url
        self._http = HttpClient(base_url=base_url, timeout_ms=timeout_ms)

    # ── payload mapping ──────────────────────────────────────────────────

    @staticmethod
    def build_payload(
        request: ChatRequest,
        default_model: String,
        stream: Bool,
    ) raises -> String:
        """Build the Anthropic Messages API request JSON.

        Maps the neutral :class:`ChatRequest` onto the Anthropic wire
        format (public so unit tests can assert the mapping directly).

        Args:
            request: Neutral chat request.
            default_model: Model to use when ``request.model`` is blank.
            stream: Whether to request an SSE streamed response.

        Returns:
            The JSON request body string.
        """
        var model = request.model if request.model != "" else default_model

        var system_text = ""
        var msg_parts = List[String]()
        for i in range(len(request.messages)):
            var m = request.messages[i].copy()
            if m.role == "system":
                if system_text != "":
                    system_text += "\n\n"
                system_text += m.content
            elif m.role == "tool":
                var content = m.content
                if m.tool_call_id != "":
                    content = "[tool_result " + m.tool_call_id + "] " + content
                msg_parts.append(
                    '{"role":"user","content":"' + _json_escape(content) + '"}'
                )
            elif m.role == "user" or m.role == "assistant":
                msg_parts.append(
                    '{"role":"' + m.role + '","content":"'
                    + _json_escape(m.content) + '"}'
                )
            # Other roles (and the ``name`` field) are dropped.

        var msgs_json = ""
        for i in range(len(msg_parts)):
            if i > 0:
                msgs_json += ","
            msgs_json += msg_parts[i]

        var temp_str = String(
            py=Python.evaluate("lambda f: str(f)")(PythonObject(request.temperature))
        )

        # Structured output: Anthropic has no native ``response_format``; a
        # concrete JSON Schema is expressed as a forced ``tool_use`` call,
        # and the keyword forms fall back to a system-prompt hint.
        var schema_json = ""
        if request.response_format != "":
            schema_json = extract_schema(request.response_format)
            if schema_json == "":
                if system_text != "":
                    system_text += "\n\n"
                system_text += (
                    "Respond with only valid JSON (no prose, no markdown "
                    "fences)."
                )

        var out = '{"model":"' + _json_escape(model) + '"'
        out += ',"max_tokens":' + String(request.max_tokens)
        out += ',"temperature":' + temp_str
        if system_text != "":
            out += ',"system":"' + _json_escape(system_text) + '"'
        out += ',"messages":[' + msgs_json + "]"
        if schema_json != "":
            out += (
                ',"tools":[{"name":"structured_output","description":"Return '
                'exactly one JSON object matching the input schema.",'
                '"input_schema":' + schema_json + '}]'
                ',"tool_choice":{"type":"tool","name":"structured_output"}'
            )
        out += ',"stream":' + ("true" if stream else "false")
        out += "}"
        return out^

    # ── wire helpers ─────────────────────────────────────────────────────

    def _post(self, body: String) raises -> Response:
        """POST a JSON payload to the Messages API with Anthropic headers.

        ``HttpClient.send`` does not resolve relative URLs, so the full
        ``<base_url>/v1/messages`` is built here.
        """
        var url = self.base_url
        if url.endswith("/"):
            url = String(url[byte = 0:url.byte_length() - 1]).copy().copy()
        url += "/v1/messages"
        var req = Request(method=Method.POST, url=url)
        req.headers.set("Content-Type", "application/json")
        req.headers.set("Accept", "application/json, text/event-stream")
        req.headers.set("x-api-key", self.api_key)
        req.headers.set("anthropic-version", self.api_version)
        req.body = _str_to_bytes(body)
        return self._http.send(req^)

    # ── non-streaming chat ───────────────────────────────────────────────

    def chat(self, request: ChatRequest) raises -> ChatResponse:
        """Send a non-streaming chat request and return the full response.

        Args:
            request: ``ChatRequest`` (stream flag is ignored; forced off).

        Returns:
            ``ChatResponse`` with joined text content, mapped stop reason
            and token usage.

        Raises:
            Error: On HTTP failure or non-2xx status.
        """
        var body = Self.build_payload(request, self.default_model, False)
        var resp = self._post(body)
        if not resp.ok():
            raise Error(
                "Anthropic HTTP " + String(resp.status) + ": " + resp.text()
            )
        return ChatResponse.from_anthropic(resp.json())

    # ── streaming chat ───────────────────────────────────────────────────

    def chat_stream(self, request: ChatRequest) raises -> List[StreamChunk]:
        """Collect all Anthropic streamed deltas into a list.

        Args:
            request: ``ChatRequest`` (stream flag is ignored; forced on).

        Returns:
            ``List[StreamChunk]`` — one chunk per text delta, with the
            final chunk carrying the mapped stop reason.
        """
        var body = Self.build_payload(request, self.default_model, True)
        var resp = self._post(body)
        if not resp.ok():
            raise Error(
                "Anthropic HTTP " + String(resp.status) + ": " + resp.text()
            )
        return _parse_anthropic_sse(resp.text())

    def chat_to_sse(self, request: ChatRequest) raises -> SseChannel:
        """Stream the Anthropic reply as Nova SSE events.

        Returns an open ``SseChannel`` with content deltas pushed as
        ``SseEvent.message(delta)`` (already closed — no caller
        bookkeeping needed).

        Args:
            request: ``ChatRequest`` (stream is forced on).

        Returns:
            A closed ``SseChannel`` holding all text deltas.
        """
        var ch = SseChannel()
        var chunks = self.chat_stream(request)
        for i in range(len(chunks)):
            if chunks[i].content != "":
                ch.push(SseEvent.message(chunks[i].content))
        ch.close()
        return ch^


# ══════════════════════════════════════════════════════════════════════════════
# Helper: direct call with simple params
# ══════════════════════════════════════════════════════════════════════════════


def chat_simple(
    provider: OpenAIProvider,
    user_message: String,
    system_prompt: String = "You are a helpful assistant.",
    model: String = "",
) raises -> ChatResponse:
    """One-shot chat convenience: send a single user message, get reply.

    Args:
        provider: An ``OpenAIProvider`` instance.
        user_message: The user's message text.
        system_prompt: System instruction (defaults to helpful assistant).
        model: Override default model (when ``""``, uses provider default).

    Returns:
        ``ChatResponse`` with the assistant's reply.
    """
    var messages = List[Message]()
    messages.append(Message.system(system_prompt))
    messages.append(Message.user(user_message))

    var model_name = model if model != "" else provider.default_model
    var req = ChatRequest(model=model_name, messages=messages, stream=False)
    return provider.chat(req)


def chat_simple_stream(
    provider: OpenAIProvider,
    user_message: String,
    system_prompt: String = "You are a helpful assistant.",
    model: String = "",
) raises -> List[StreamChunk]:
    """One-shot streaming chat: send a single user message, get stream.

    Args:
        provider: An ``OpenAIProvider`` instance.
        user_message: The user's message text.
        system_prompt: System instruction.
        model: Override default model.

    Returns:
        ``List[StreamChunk]`` with content deltas.
    """
    var messages = List[Message]()
    messages.append(Message.system(system_prompt))
    messages.append(Message.user(user_message))

    var model_name = model if model != "" else provider.default_model
    var req = ChatRequest(model=model_name, messages=messages, stream=True)
    return provider.chat_stream(req)
