"""Nova SSE helpers — thin, ergonomic wrappers over Flare's SSE primitives.

Re-exports: ``SseChannel``, ``SseEvent``, ``stream_sse_response``,
``sse_response``, ``format_sse_event`` from ``flare.http.sse``.

Adds:
- ``SseHelper`` — convenience static constructor for Nova handler patterns.
- ``nova_sse_stream()`` — synchronous producer pattern (bounded streams).
- ``background_sse_stream()`` — async producer via Python thread for
  open-ended / LLM-token generation streaming.
- ``StreamingResponse`` — struct with builder methods for content-type
  detection and chunked transfer.

Example — LLM streaming via background thread:

    from nova.http.sse import background_sse_stream

    def llm_chat(req) raises -> Response:
        @parameter
        def produce(mut ch: SseChannel) raises:
            for token in generate_tokens(prompt):
                ch.push(SseEvent.message(token))
                time.sleep(0.05)
            ch.close()

        return background_sse_stream(produce)

Example — raw chunked streaming (not SSE):

    from nova.http.sse import StreamingResponse

    def download(req) raises -> Response:
        def producer(mut ch: SseChannel) raises:
            for chunk in read_large_file():
                ch.push(SseEvent.message(chunk))
            ch.close()
        return background_sse_stream(producer,
                                      content_type="application/octet-stream")
"""

from flare.http.sse import (
    SseChannel,
    SseEvent,
    stream_sse_response,
    sse_response,
    format_sse_event,
)
from flare.http import Response, stream_response
from flare.http.body import ChunkSource
from flare.http.cancel import Cancel
from std.collections import List
from std.python import Python, PythonObject
from nova.core.request import NovaRequest
from nova.http.streaming import StreamingResponse as _StreamingResponse


# ── Re-exports ────────────────────────────────────────────────────────────────


# ── Byte helpers ──────────────────────────────────────────────────────────────


def _to_bytes(s: String) -> List[UInt8]:
    """Copy a String's bytes into a ``List[UInt8]`` (byte-exact, UTF-8-safe)."""
    var bytes = List[UInt8](capacity=s.byte_length())
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        bytes.append(p[unsafe_offset=i])
    return bytes^


# ── SseHelper ─────────────────────────────────────────────────────────────────


struct SseHelper:
    """Convenience static methods for SSE in Nova handlers."""

    @staticmethod
    def channel() -> SseChannel:
        return SseChannel()

    @staticmethod
    def send_event(mut ch: SseChannel, data: String):
        ch.push(SseEvent.message(data))

    @staticmethod
    def send_named(mut ch: SseChannel, name: String, data: String):
        ch.push(SseEvent.named(name, data))

    @staticmethod
    def close_channel(mut ch: SseChannel):
        ch.close()

    @staticmethod
    def streaming_response(var ch: SseChannel) raises -> Response:
        return stream_sse_response(ch^)


# ── SSE authentication ────────────────────────────────────────────────────────


def _constant_time_eq(a: String, b: String) raises -> Bool:
    """Constant-time string equality via ``hmac.compare_digest``."""
    var hmac = Python.import_module("hmac")
    var ok = Python.evaluate(
        "lambda h, x, y: h.compare_digest(x, y)"
    )(hmac, PythonObject(a), PythonObject(b))
    return Int(py=Python.int(ok)) != 0


def sse_bearer_ok(req: NovaRequest, token: String) raises -> Bool:
    """Check a Bearer token on an SSE request (constant-time).

    Accepts the token from ``Authorization: Bearer <token>`` (server
    clients) or the ``?token=<token>`` query parameter — browser
    ``EventSource`` cannot set request headers, so the query param is
    the standard SSE auth channel.  Comparison uses
    ``hmac.compare_digest`` to avoid timing side-channels.

    When *token* is ``""`` (not configured) the guard always passes, so
    enabling auth is purely additive and existing endpoints keep
    working.

    Args:
        req: The incoming request (headers + query already parsed).
        token: The expected token; ``""`` disables the check.

    Returns:
        True when the request carries the expected token.
    """
    if token == "":
        return True
    var auth = req.header("Authorization")
    if auth != "":
        var parts = auth.split(" ")
        if (
            len(parts) >= 2
            and String(parts[0]).lower() == "bearer"
            and String(parts[1]) != ""
        ):
            return _constant_time_eq(token, String(parts[1]))
    var qtoken = req.query("token")
    if qtoken != "":
        return _constant_time_eq(token, qtoken)
    return False


def sse_unauthorized() raises -> Response:
    """A ``401`` JSON response for a failed SSE auth guard.

    Includes ``WWW-Authenticate: Bearer`` so clients know how to
    retry.  The compact JSON body gives curl / EventSource consumers a
    clear reason instead of an opaque empty stream.
    """
    var resp = Response(status=401)
    resp.headers.set("Content-Type", "application/json")
    resp.headers.set("WWW-Authenticate", "Bearer")
    resp.body = _to_bytes(String('{"error":"unauthorized"}'))
    return resp^


# ── One-shot (synchronous) streaming helper ───────────────────────────────────


def nova_sse_stream(
    produce: def(mut SseChannel, NovaRequest) raises thin -> None,
    req: NovaRequest,
) raises -> Response:
    """Create an SSE streaming response with a synchronous producer.

    Calls ``produce(ch, req)`` to fill the channel, then closes it
    and returns ``stream_sse_response(ch)``.  Because the producer
    runs synchronously, this is best for bounded streams with a
    fixed number of events.

    For open-ended / background-produced streams, use
    :func:`background_sse_stream`.
    """
    var ch = SseChannel()
    produce(ch, req)
    ch.close()
    return stream_sse_response(ch^)


# ── Background-thread SSE streaming ───────────────────────────────────────────


def background_sse_stream(
    produce: def(mut SseChannel) raises thin -> None,
    content_type: String = "text/event-stream",
) raises -> Response:
    """Create an SSE streaming response with a synchronous producer.

    NOTE: despite the name, this helper runs *produce* to completion
    synchronously before returning — it is a convenience alias of
    :func:`nova_sse_stream` with content-type control, NOT a background
    producer.  For a genuine background stream (handler returns
    immediately while a Python thread fills the response), use
    :func:`nova.http.streaming.background_stream_response`.

    Args:
        produce: Callback ``(mut SseChannel)`` that fills the channel.
        content_type: Content-Type header value.

    Returns:
        ``Response`` with streaming body.
    """
    var ch = SseChannel()
    produce(ch)
    ch.close()

    var resp = stream_sse_response(ch^)
    if content_type != "text/event-stream":
        resp.headers.set("Content-Type", content_type)
    return resp^


# ── StreamingResponse builder ────────────────────────────────────────────────


struct StreamingResponse:
    """Builder for streaming (chunked) HTTP responses.

    Provides a fluent API for creating streaming responses with
    custom content types and optional SSE formatting.

    Example::

        def handler(req) raises -> Response:
            return StreamingResponse.from_iterable(
                ["chunk1", "chunk2", "chunk3"],
                content_type="text/plain",
            )
    """

    @staticmethod
    def from_iterable(
        chunks: List[String],
        content_type: String = "text/plain",
    ) raises -> Response:
        """Create a chunked response from a list of strings.

        Each string becomes a raw chunk in the response body with
        ``Transfer-Encoding: chunked`` (no SSE ``data:`` framing).
        Delegates to :class:`nova.http.streaming.StreamingResponse`.

        Args:
            chunks: Pre-computed list of content chunks.
            content_type: Content-Type header value.

        Returns:
            ``Response`` with chunked transfer encoding.
        """
        return _StreamingResponse.from_iterable(chunks, content_type=content_type)

    @staticmethod
    def from_producer(
        producer: def(mut SseChannel) raises thin -> None,
        content_type: String = "text/event-stream",
    ) raises -> Response:
        """Create a streaming response from a background producer.

        Equivalent to :func:`background_sse_stream` but with explicit
        content-type control.

        Args:
            producer: Callback ``(mut SseChannel)`` that pushes content.
            content_type: Content-Type header value.

        Returns:
            ``Response`` with streaming body.
        """
        return background_sse_stream(producer, content_type=content_type)


# ── Configurable heartbeat ────────────────────────────────────────────────────


@fieldwise_init
struct SseHeartbeatConfig(Copyable):
    """Configuration for interval-based SSE heartbeats.

    Fields:
        interval_ms: Minimum wall-clock gap between heartbeat frames
            (default 15000 — comfortably under common proxy idle
            timeouts of 60s).
        event_name: When non-empty, each heartbeat is a named SSE event
            (``event: <name>``) so clients can bind an
            ``EventSource`` listener and treat missing pings as a dead
            stream.  When empty, only the invisible ``: keep-alive``
            comment form is used.
    """

    var interval_ms: Int
    var event_name: String


struct HeartbeatSseChannel(ChunkSource, Movable):
    """Interval-aware SSE source over an inner :class:`SseChannel`.

    Each pull returns, in priority order:

    1. The next pending event from the inner channel (non-empty queue).
    2. A heartbeat frame when the channel is empty and *interval_ms*
       has elapsed since the previous heartbeat.
    3. The invisible ``: keep-alive`` comment when the channel is empty
       but the interval has not elapsed — the reactor always has bytes
       to flush without flooding the wire with heartbeat frames.
    4. ``None`` once the inner channel is closed AND drained.

    The source never returns an empty payload: the reactor skips empty
    chunks and would otherwise spin on an open idle stream.
    """

    var _inner: SseChannel
    var _interval_ms: Int
    var _event_name: String
    var _last_hb_ms: Int

    def __init__(out self, channel: SseChannel, config: SseHeartbeatConfig):
        self._inner = channel.copy()
        self._interval_ms = config.interval_ms
        self._event_name = config.event_name
        self._last_hb_ms = -1

    def _now_ms(self) raises -> Int:
        """Wall-clock milliseconds via Python ``time.time()``."""
        var tm = Python.import_module("time")
        return Int(py=Python.int(tm.time() * 1000.0))

    @staticmethod
    def _comment_frame() raises -> List[UInt8]:
        """The invisible keep-alive comment (``": keep-alive\\n\\n"``)."""
        return _to_bytes(String(": keep-alive\n\n"))

    def _heartbeat_frame(self) raises -> List[UInt8]:
        """The heartbeat frame: a named event when configured, else the
        keep-alive comment."""
        if self._event_name != "":
            return _to_bytes(
                "event: " + self._event_name + "\ndata: {}\n\n"
            )
        return self._comment_frame()

    def next(mut self, cancel: Cancel) raises -> Optional[List[UInt8]]:
        """Yield the next SSE frame — see the class docstring."""
        if cancel.cancelled():
            return Optional[List[UInt8]]()
        if self._inner.pending() > 0:
            var ev = self._inner.next(cancel)
            if ev:
                self._last_hb_ms = self._now_ms()
                return ev^
        if self._inner.is_closed():
            return Optional[List[UInt8]]()
        var now = self._now_ms()
        if self._last_hb_ms < 0 or (now - self._last_hb_ms) >= self._interval_ms:
            self._last_hb_ms = now
            return Optional[List[UInt8]](self._heartbeat_frame())
        return Optional[List[UInt8]](self._comment_frame())


def heartbeat_sse_response(
    channel: SseChannel, config: SseHeartbeatConfig
) raises -> Response:
    """Build a streaming SSE :class:`Response` with configured heartbeats.

    The returned response carries a :class:`HeartbeatSseChannel` source
    over *channel*, so events stream as normal while an idle connection
    emits a heartbeat at least every ``config.interval_ms`` (as a named
    ``event`` when ``config.event_name`` is set).

    Args:
        channel: The event channel to stream.
        config: Heartbeat interval + event name.

    Returns:
        ``Response`` with the SSE headers and streaming body.
    """
    var src = HeartbeatSseChannel(channel, config)
    var resp = stream_response[HeartbeatSseChannel](src^)
    resp.headers.set("Content-Type", "text/event-stream")
    resp.headers.set("Cache-Control", "no-cache")
    resp.headers.set("Connection", "keep-alive")
    resp.headers.set("X-Accel-Buffering", "no")
    return resp^


# ── LLM-style demo helper ─────────────────────────────────────────────────────


def simulate_llm_tokens(
    text: String, delay_ms: Int = 0
) raises -> List[String]:
    """Split *text* into token-sized chunks for LLM typing effects.

    Splits on codepoints (not bytes) so multi-byte UTF-8 text
    (Chinese, emoji, ...) is never broken mid-sequence.  In a real
    application you would replace this with actual LLM token
    streaming; this helper exists for demo purposes.

    Args:
        text: The full response text to simulate.
        delay_ms: Ignored in sync producer (for API parity). Real
            streaming would sleep between yields.

    Returns:
        A ``List[String]`` of small (1-4 char) chunks.
    """
    var cps = List[String]()
    for cp in text.codepoint_slices():
        cps.append(String(cp))
    var tokens = List[String]()
    var i = 0
    var n = len(cps)

    while i < n:
        var chunk_len = 1 + (i % 3)
        var end = i + chunk_len
        if end > n:
            end = n
        var chunk = String(capacity=chunk_len * 4 + 1)
        for k in range(i, end):
            chunk += cps[k]
        tokens.append(chunk)
        i = end

    return tokens^
