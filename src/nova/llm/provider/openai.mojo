"""OpenAI-compatible chat provider via native HTTP.

Split out of ``provider.mojo`` (architecture debt #4: god-file cleanup)
into the ``nova.llm.provider`` subpackage.  Talks to
``/chat/completions`` directly with Flare's ``HttpClient`` — no Python
``openai`` SDK — and re-exports the one-shot convenience helpers
``chat_simple`` / ``chat_simple_stream``.
"""

from std.collections import List
from std.python import Python, PythonObject
from std.os import getenv

from nova.http.client import ClientConfig, HttpClient, RetryPolicy, Timeout, request
from nova.http.request import Request, Method
from nova.http.response import Response
from nova.http.headers import HeaderMap
from nova.http.sse import stream_response, SseChannel, SseEvent
from nova.llm.structured import render_response_format
from nova.llm.streaming import OpenAISseSource
from nova.llm.types import Message, ChatRequest, ChatResponse, StreamChunk
from flare.http._client.client_stream import ClientStream  # TODO(flare 0.4.2): 改从 flare.http 公开导入

from nova.llm.provider.wire import _json_escape, _str_to_bytes
from nova.llm.provider.sse import _parse_openai_sse, ContentDeltaSseSource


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
        retry: Retry policy for the non-streaming call.  The default is
               *no* retries (what this provider always did); pass
               ``RetryPolicy.standard()`` for two retries with doubling
               backoff on 429/5xx.  The same policy object is what
               ``nova.http.client.request`` drives, so LLM calls and
               plain HTTP calls retry the same way.
    """
    var _http: HttpClient
    var api_key: String
    var default_model: String
    var base_url: String
    var retry: RetryPolicy
    """Retry policy for non-streaming calls (``RetryPolicy()`` = none)."""
    var _cfg: ClientConfig
    """Timeout + retry handed to :func:`nova.http.client.request`.

    ``base_url`` stays empty: :meth:`_post` builds absolute URLs, and
    the streaming paths keep using ``_http`` directly.
    """

    def __init__(
        out self,
        api_key: String = "",
        base_url: String = "https://api.openai.com/v1",
        default_model: String = "gpt-4o",
        timeout_ms: Int = 60_000,
        retry: RetryPolicy = RetryPolicy(),
    ):
        var key = api_key
        if key == "":
            key = getenv("OPENAI_API_KEY", "")
        self.api_key = key
        self.default_model = default_model
        self.base_url = base_url
        self.retry = retry.copy()
        self._cfg = ClientConfig()
        self._cfg.timeout = Timeout.of(timeout_ms)
        self._cfg.retry = retry.copy()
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
            py=Python.import_module("builtins").str(
                PythonObject(request.temperature)
            )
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

        Goes through :func:`nova.http.client.request` so the timeout and
        retry policy in ``self.retry`` apply — including the whole-call
        budget, which is what keeps a retrying call from outliving the
        caller's deadline.
        """
        var url = self.base_url
        if url.endswith("/"):
            url = String(url[byte = 0:url.byte_length() - 1]).copy().copy()
        url += "/chat/completions"
        var cfg = self._cfg.copy()
        cfg.headers.set("Content-Type", "application/json")
        cfg.headers.set("Accept", "application/json, text/event-stream")
        if self.api_key != "":
            cfg.headers.set("Authorization", "Bearer " + self.api_key)
        return request(cfg, Method.POST, url, body)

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

    # ── public stream sources (apps may observe/forward deltas) ─────────

    def _chat_url(self) raises -> String:
        """The full ``<base_url>/chat/completions`` URL."""
        var url = self.base_url
        if url.endswith("/"):
            var trimmed = String(url[byte=0:url.byte_length() - 1])
            url = trimmed^
        url += "/chat/completions"
        return url^

    def _chat_headers(self) raises -> HeaderMap:
        """Request headers for the streaming POST."""
        var hm = HeaderMap()
        if self.api_key.byte_length() > 0:
            hm.set("Authorization", "Bearer " + self.api_key)
        return hm^

    def stream_source_tls(
        self, request: ChatRequest, want_usage: Bool = False
    ) raises -> ContentDeltaSseSource[ClientStream]:
        """An incremental content source over a TLS upstream download.

        Each ``next()`` yields one ``data: {"content":...}`` SSE event as
        the model produces it.  Public so callers can wrap the stream
        (e.g. persist the reply at end-of-stream) and still use Nova's
        SSE framing.  With ``want_usage`` set, the upstream usage trailer
        is surfaced as a terminal ``data:`` frame after the last delta.
        """
        var body = Self.build_payload(request, self.default_model, True)
        var dl = self._http.post_streaming(
            self._chat_url(), body, self._chat_headers()
        )
        if dl.status < 200 or dl.status >= 300:
            raise Error(
                "OpenAI HTTP " + String(dl.status) + ": streaming rejected"
            )
        return ContentDeltaSseSource[ClientStream](
            OpenAISseSource[ClientStream](dl^), want_usage
        )

    def stream_source_clear(
        self, request: ChatRequest, want_usage: Bool = False
    ) raises -> ContentDeltaSseSource[ClientStream]:
        """Cleartext twin of :meth:`stream_source_tls`.

        Used when ``base_url`` is ``http://`` — Flare's
        ``post_streaming`` is HTTPS-only, while
        ``post_streaming_clear`` streams the same way over plaintext.
        """
        var body = Self.build_payload(request, self.default_model, True)
        var dl = self._http.post_streaming_clear(
            self._chat_url(), body, self._chat_headers()
        )
        if dl.status < 200 or dl.status >= 300:
            raise Error(
                "OpenAI HTTP " + String(dl.status) + ": streaming rejected"
            )
        return ContentDeltaSseSource[ClientStream](
            OpenAISseSource[ClientStream](dl^), want_usage
        )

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

        The upstream connection uses a 60s read bound (``SO_RCVTIMEO``)
        so a stalled model surfaces as an error instead of blocking the
        reactor forever. Note the reactor is single-threaded: while
        ``next()`` waits on the upstream socket, other connections are
        not served.

        HTTPS and cleartext ``http://`` bases are both supported.

        Args:
            request: ``ChatRequest`` (stream is forced on).

        Returns:
            A streaming ``Response`` (``text/event-stream``) whose body
            ends when the upstream stream does.
        """
        var url = self._chat_url()
        var resp: Response
        if url.startswith("https://"):
            resp = stream_response(self.stream_source_tls(request))
        else:
            resp = stream_response(self.stream_source_clear(request))
        resp.headers.set("Content-Type", "text/event-stream")
        resp.headers.set("Cache-Control", "no-cache")
        resp.headers.set("X-Accel-Buffering", "no")
        return resp^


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
