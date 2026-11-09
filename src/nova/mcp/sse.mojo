"""MCP SSE notification subscription — stream frames from an MCP server.

Middle layer of ``nova.mcp.client``'s sibling modules: depends on
:mod:`nova.mcp.wire` for ``_object_has``, and is consumed by the
:class:`McpClient` struct in :mod:`nova.mcp.client`.
"""

from std.collections import Optional
from std.python import Python, PythonObject
from json.value import Value
from json.prelude import loads, dumps

from flare.tcp import TcpStream
from flare.http import HttpDownload

from nova.mcp.wire import _object_has


def _split_base_url(url: String) raises -> Tuple[String, UInt16, String]:
    """Split ``http://host[:port][/path]`` into ``(host, port, path)``.

    Only cleartext ``http://`` endpoints are supported for the SSE
    subscription transport (matches the flare ``HttpDownload`` path used
    here).
    """
    var rest = url
    if rest.startswith("http://"):
        var scheme_stripped = rest
        rest = String(scheme_stripped[byte = 7:])
    elif rest.startswith("https://"):
        raise Error(
            "MCP SSE subscription currently requires cleartext http:// URLs"
        )
    var slash = rest.find("/")
    var authority = rest
    var path = "/"
    if slash != -1:
        var auth_src = rest
        authority = String(auth_src[byte = 0:slash])
        var path_src = rest
        path = String(path_src[byte = slash:])
    var host = authority
    var port: UInt16 = 80
    var colon = authority.find(":")
    if colon != -1:
        var host_src = authority
        host = String(host_src[byte = 0:colon])
        var port_src = authority
        var port_str = String(port_src[byte = colon + 1:])
        port = UInt16(Int(port_str))
    return Tuple[String, UInt16, String](host, port, path)


struct McpNotification(Movable, Copyable):
    """One SSE frame received from the MCP server.

    Notifications (``mcp_notify`` broadcasts) carry a method and no id;
    server-initiated *requests* such as ``sampling/createMessage`` carry
    an id and must be answered with :meth:`McpClient.reply_to_sampling`.
    """

    var method: String
    var params: String
    var is_request: Bool
    var request_id: Int

    def __init__(
        out self,
        method: String = "",
        params: String = "{}",
        is_request: Bool = False,
        request_id: Int = -1,
    ):
        self.method = method
        self.params = params
        self.is_request = is_request
        self.request_id = request_id


def _pop_sse_frame(
    var buf: String,
) raises -> Tuple[String, String, Bool]:
    """Pop the first complete SSE frame from *buf*.

    Returns ``(frame, rest, found)``. The blank-line terminator may be
    ``\\n\\n`` (LF) or ``\\r\\n\\r\\n`` (CRLF) — both are legal SSE;
    the MCP client used to split on LF only, so a server or proxy
    emitting CRLF was never split (unbounded buffer, no notifications
    ever parsed). Same normalization rule as ``llm/streaming.mojo``
    ("OpenAI sends LF, Anthropic CRLF"). Stray ``\\r\\n`` line endings
    inside the frame are normalized to ``\\n`` for the line parser.
    """
    var lf = buf.find("\n\n")
    var crlf = buf.find("\r\n\r\n")
    var idx = -1
    var skip = 2
    if crlf != -1 and (lf == -1 or crlf < lf):
        idx = crlf
        skip = 4
    elif lf != -1:
        idx = lf
    if idx == -1:
        return Tuple("", buf^, False)
    var frame = String(buf[byte = 0:idx]).copy()
    var rest = String(buf[byte = idx + skip:]).copy()
    # Normalize CR line endings so ``_parse_notification``'s LF split
    # sees clean lines.
    var norm = String()
    var lines = frame.split("\r\n")
    for i in range(len(lines)):
        if i > 0:
            norm += "\n"
        norm += lines[i]
    return Tuple(norm^, rest^, True)


def _parse_notification(frame: String) raises -> McpNotification:
    """Parse an ``SSE data:`` frame payload into :class:`McpNotification`."""
    var payload = ""
    var lines = frame.split("\n")
    for i in range(len(lines)):
        var line = lines[i]
        if line.startswith("data:"):
            var p = String(line[byte = 5:])
            if p.startswith(" "):
                p = String(p[byte = 1:]).copy()
            payload += p
    if payload == "":
        return McpNotification()
    var val = loads(payload)
    var method = ""
    if _object_has(val, "method"):
        method = val["method"].string_value()
    var is_request = False
    var request_id = -1
    if _object_has(val, "id"):
        is_request = True
        var idv = val["id"]
        if idv.is_int():
            request_id = Int(idv.int_value())
    var params = "{}"
    if _object_has(val, "params"):
        params = dumps(val["params"])
    return McpNotification(
        method=method,
        params=params,
        is_request=is_request,
        request_id=request_id,
    )


struct McpNotificationStream(Movable):
    """A persistent SSE subscription to one MCP server.

    Created by :meth:`McpClient.open_notification_stream`.  Each
    ``next()`` returns the next notification/request frame, or ``None``
    when the receive window elapsed without new bytes (the stream stays
    alive and the caller retries).  The underlying GET connection stays
    open until ``close()`` or stream destruction.
    """

    var _done: Bool
    var _buf: String
    var _dl: HttpDownload[TcpStream]

    def __init__(
        out self,
        var dl: HttpDownload[TcpStream],
        done: Bool = False,
        buf: String = "",
    ):
        self._done = done
        self._buf = buf
        self._dl = dl^

    def next(mut self) raises -> Optional[McpNotification]:
        """Return the next SSE frame, or ``None`` on receive timeout."""
        while True:
            var frame = self._extract_frame()
            if frame != "":
                var notif = _parse_notification(frame)
                # Skip heartbeat / comment frames (": keep-alive") — they
                # carry neither a method nor an id.
                if notif.method == "" and notif.request_id == -1:
                    continue
                return Optional[McpNotification](notif^)
            if self._done:
                return Optional[McpNotification]()
            try:
                var chunk = self._dl.read_chunk()
                if len(chunk) == 0:
                    self._done = True
                    continue
                self._buf += String(unsafe_from_utf8=Span[UInt8, _](chunk))
            except:
                # Receive timeout — no bytes arrived yet; keep the stream.
                return Optional[McpNotification]()

    def close(mut self):
        """Terminate the subscription.

        Covenant: idempotent (the ``_done`` flag guards re-entry) and
        never raises.
        """
        self._done = True

    def _extract_frame(mut self) raises -> String:
        """Pop one complete SSE frame from the buffer (see
        :func:`_pop_sse_frame`)."""
        var buf = self._buf
        var popped = _pop_sse_frame(buf)
        if popped[2] == False:
            return ""
        var rest = popped[1]
        self._buf = rest
        var frame = popped[0]
        return frame^
