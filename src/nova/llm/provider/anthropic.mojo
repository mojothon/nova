"""Anthropic Messages API provider via native HTTP (no Python SDK).

Split out of ``provider.mojo`` (architecture debt #4: god-file cleanup)
into the ``nova.llm.provider`` subpackage.  Talks to the Anthropic
Messages API directly with Flare's ``HttpClient``.
"""

from std.collections import List
from std.python import Python, PythonObject
from std.os import getenv

from nova.http.client import HttpClient
from nova.http.request import Request, Method
from nova.http.response import Response
from nova.http.sse import SseChannel, SseEvent
from nova.llm.structured import extract_schema
from nova.llm.types import ChatRequest, ChatResponse, StreamChunk

from nova.llm.provider.wire import _json_escape, _str_to_bytes
from nova.llm.provider.sse import _parse_anthropic_sse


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
