"""nova 生产 HTTP/1.1 keep-alive 客户端连接 —— flare 0.4.x 池的替代。

**为什么存在**：flare 0.4.x 的 ``HttpClient.with_pool()`` 名义上提供
idle 连接池,实测(402 轮,2026-12-05)三个顺序请求的服务器统计
``X-Req-On-Conn`` 全为 1 —— 每请求一条新 TCP 连接,复用彻底失效。
flare 0.3.1(2026-10-08 实测是复用的)又与 mojo 1.2 不兼容,无法降级。
``PinnedTransport`` 断言(pooled call rides the same connection)因此
红了数周而无人发现 —— gates fast 不含它。这一模块让 nova 自己管理
连接复用,不再依赖 flare 的池行为。

**手法**:与 ``McpClient.open_notification_stream`` 的 SSE 订阅同源 ——
一条 ``TcpStream`` 上手写 HTTP/1.1 请求(含 ``Connection: keep-alive``),
按状态行 + 头块 + ``Content-Length``/chunked 解析响应成 flare
``Response``,连接保留给下一次请求。服务器声明 ``Connection: close``,
或响应既无 ``Content-Length`` 也非 chunked(EOF 定界)时,连接作废,
下一次请求自动重连 —— 与 :RFC:`9110` 的 keep-alive 规则一致。

**范围**:cleartext ``http://``(与 SSE 订阅一致);重试、超时预算、
鉴权头仍由上层的 ``request_on``/``ClientConfig`` 负责 —— 这里只管
"把一个 attempt 送出去,并让 TCP 连接活到下一个 attempt"。

**为什么不复用测试栈的 ``nova.testing.transport``**:那是测试栈,
生产模块不 import 测试目录;这里的字节辅助是就地重实现,保持
``src/nova`` 单向分层(src → 测试,反向禁止)。
"""

from flare.http import Response
from flare.tcp import TcpStream
from std.memory.alloc import unsafe_alloc


comptime _READ_CHUNK = 4096
"""Socket read granularity — one attempt reads in these chunks."""


# ═══════════════════════════════════════════════════════════════════
#  Byte helpers — same shapes as nova/testing/transport.mojo, but
#  re-implemented here so src/ never imports the test stack.
# ═══════════════════════════════════════════════════════════════════


def _crlfcrlf() -> List[UInt8]:
    """Four bytes marking the end of a head block."""
    var out = List[UInt8]()
    out.append(13)
    out.append(10)
    out.append(13)
    out.append(10)
    return out^


def _find_bytes(buf: List[UInt8], needle: List[UInt8]) -> Int:
    """First index of ``needle`` in ``buf``, or -1."""
    if len(needle) == 0 or len(buf) < len(needle):
        return -1
    for i in range(len(buf) - len(needle) + 1):
        var matched = True
        for j in range(len(needle)):
            if buf[i + j] != needle[j]:
                matched = False
                break
        if matched:
            return i
    return -1


def _find_bytes_at(buf: List[UInt8], needle: List[UInt8], start: Int) -> Int:
    """First index of ``needle`` at or after ``start``, or -1."""
    if len(needle) == 0 or start < 0:
        return -1
    for i in range(start, len(buf) - len(needle) + 1):
        var matched = True
        for j in range(len(needle)):
            if buf[i + j] != needle[j]:
                matched = False
                break
        if matched:
            return i
    return -1


def _slice_text(buf: List[UInt8], from_index: Int, to_index: Int) -> String:
    """Bytes ``[from_index, to_index)`` rendered as text."""
    var lo = from_index if from_index > 0 else 0
    var hi = to_index if to_index < len(buf) else len(buf)
    var part = List[UInt8]()
    for i in range(lo, hi):
        part.append(buf[i])
    return String(unsafe_from_utf8=Span[UInt8, _](part))


def _header_value_in(buf: List[UInt8], header_end: Int, name: String) -> String:
    """Case-insensitive header lookup inside a raw head block."""
    var head = _slice_text(buf, 0, header_end)
    var lines = head.split("\r\n")
    for i in range(len(lines)):
        var line = String(lines[i])
        var colon = line.find(":")
        if colon <= 0:
            continue
        var candidate = String(line[byte=0:colon])
        if String(candidate.strip().lower()) == name:
            return String(String(line[byte=colon + 1:]).strip())
    return ""


def _parse_int_or_zero(text: String) -> Int:
    """Leading decimal digits of ``text`` as an Int (junk reads as 0)."""
    var value = 0
    for b in text.as_bytes():
        if b >= 48 and b <= 57:
            value = value * 10 + (Int(b) - 48)
        else:
            break
    return value


def _parse_hex(text: String) -> Int:
    """Parse a hex chunk-size (unparseable pieces read as 0)."""
    var value = 0
    for b in text.as_bytes():
        if b >= 48 and b <= 57:
            value = value * 16 + (Int(b) - 48)
        elif b >= 97 and b <= 102:
            value = value * 16 + (Int(b) - 87)
        elif b >= 65 and b <= 70:
            value = value * 16 + (Int(b) - 55)
        else:
            break
    return value


def _byte_slice(text: String, start: Int) -> String:
    """``text[start:]`` as an independent copy (no borrow aliasing)."""
    var out = List[UInt8]()
    var bs = text.as_bytes()
    for i in range(start, len(bs)):
        out.append(bs[i])
    return String(unsafe_from_utf8=Span[UInt8, _](out^))


def _byte_slice_to(text: String, end: Int) -> String:
    """``text[:end]`` as an independent copy (no borrow aliasing)."""
    var out = List[UInt8]()
    var bs = text.as_bytes()
    for i in range(0, end if end < len(bs) else len(bs)):
        out.append(bs[i])
    return String(unsafe_from_utf8=Span[UInt8, _](out^))


def _split_base_url(url: String) raises -> Tuple[String, UInt16, String]:
    """Split ``http://host[:port][/path]`` into ``(host, port, path)``.

    Cleartext ``http://`` only — the keep-alive transport does not do
    TLS (the SSE subscription transport has the same constraint).
    """
    var rest = url
    if rest.startswith("http://"):
        rest = _byte_slice(url, 7)
    elif rest.startswith("https://"):
        raise Error(
            "keep-alive transport currently requires cleartext http:// URLs"
        )
    var slash = rest.find("/")
    var authority = rest
    var path = "/"
    if slash != -1:
        authority = _byte_slice_to(rest, slash)
        path = _byte_slice(rest, slash)
    var host = authority
    var port: UInt16 = 80
    var colon = authority.find(":")
    if colon != -1:
        host = _byte_slice_to(authority, colon)
        var port_str = _byte_slice(authority, colon + 1)
        port = UInt16(Int(port_str))
    return Tuple[String, UInt16, String](host, port, path)


def _str_to_bytes(text: String) -> List[UInt8]:
    """``String`` to its UTF-8 bytes."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _status_of_head(head: String) -> Int:
    """The numeric status from a ``HTTP/1.1 200 OK`` line (0 if absent)."""
    var lines = head.split("\r\n")
    if len(lines) == 0:
        return 0
    var sl = String(lines[0])
    var sp1 = sl.find(" ")
    if sp1 <= 0:
        return 0
    var rest = String(sl[byte=sp1 + 1:])
    var sp2 = rest.find(" ")
    if sp2 > 0:
        return _parse_int_or_zero(String(rest[byte=0:sp2]))
    return _parse_int_or_zero(rest)


def _status_forbids_body(status: Int) -> Bool:
    """RFC 9110: 1xx, 204 and 304 replies never carry a body (407 轮).

    A 304 may still name ``Content-Length`` — it describes the selected
    representation, not this message.  Reading that many bytes would eat
    into the next reply on a keep-alive connection, or hang until EOF.
    """
    return status < 200 or status == 204 or status == 304


def _reply_complete(buf: List[UInt8], no_body: Bool) -> Bool:
    """Is there a whole response in ``buf`` already?

    Same three cases as the test-stack reader: ``HEAD`` (headers only),
    ``Transfer-Encoding: chunked`` (terminal ``0`` chunk), and
    ``Content-Length`` (headers + that many body bytes).  A reply with
    none of these is EOF-delimited and only complete when the read hit
    zero — the caller handles that via the read loop's ``n <= 0`` exit.
    Statuses that forbid a body (1xx/204/304) are complete at the header
    terminator regardless of the framing headers they carry.
    """
    var header_end = _find_bytes(buf, _crlfcrlf())
    if header_end < 0:
        return False
    if no_body:
        return True
    if _status_forbids_body(_status_of_head(_slice_text(buf, 0, header_end))):
        return True
    var head = _slice_text(buf, 0, header_end).lower()
    if head.find("transfer-encoding:") >= 0 and head.find("chunked") >= 0:
        # terminal chunk: "0\r\n" followed by the trailer CRLF
        for i in range(header_end + 4, len(buf) - 2):
            if (
                buf[i] == 48
                and buf[i + 1] == 13
                and buf[i + 2] == 10
            ):
                return True
        return False
    var cl = _header_value_in(buf, header_end, "content-length")
    if cl == "":
        return False
    return len(buf) >= header_end + 4 + _parse_int_or_zero(cl)


def _decode_chunked(buf: List[UInt8], header_end: Int) -> List[UInt8]:
    """Reassemble a chunked body (sizes, trailers and CRLFs stripped)."""
    var out = List[UInt8]()
    var pos = header_end + 4
    while pos < len(buf):
        # chunk-size line
        var line_end = pos
        while line_end + 1 < len(buf) and not (
            buf[line_end] == 13 and buf[line_end + 1] == 10
        ):
            line_end += 1
        if line_end + 1 >= len(buf):
            break
        var size = _parse_hex(_slice_text(buf, pos, line_end))
        if size == 0:
            break
        var body_start = line_end + 2
        if body_start + size > len(buf):
            break
        for i in range(body_start, body_start + size):
            out.append(buf[i])
        pos = body_start + size + 2  # skip chunk body + its CRLF
    return out^


# ═══════════════════════════════════════════════════════════════════
#  The connection
# ═══════════════════════════════════════════════════════════════════


struct KeepAliveConn(Movable):
    """One reusable cleartext HTTP/1.1 connection to ``host:port``.

    Lives inside an ``ArcPointer`` (see ``PooledTransport``): shared,
    long-lived, created once for the caller's lifetime.  ``request``
    serialises the call, keeps the stream open afterwards, and reuses
    it for the next call — a fresh socket is dialed only when there is
    no live stream or the server said ``Connection: close``.
    """

    var base_url: String
    var host: String
    var port: UInt16
    var timeout_ms: Int
    var stream: Optional[TcpStream]
    var per_request: List[Tuple[String, String]]
    """Headers appended to every request on this connection.

    flare's ``HeaderMap`` cannot be iterated, so the caller maintains
    the per-call headers here directly (MCP's session id and bearer
    token, say) via :meth:`set_request_header` / :meth:`drop_request_header`.
    """

    def __init__(out self, base_url: String, timeout_ms: Int):
        # URL parsing is deferred to _dial — it raises, and this struct is
        # built from non-raising constructors (MCP client's __init__).
        self.base_url = base_url
        self.host = ""
        self.port = 80
        self.timeout_ms = timeout_ms
        self.stream = Optional[TcpStream](None)
        self.per_request = List[Tuple[String, String]]()

    def __moveinit__(out self, owned old: Self):
        self.base_url = old.base_url^
        self.host = old.host^
        self.port = old.port
        self.timeout_ms = old.timeout_ms
        self.stream = old.stream^
        self.per_request = old.per_request^

    def set_request_header(mut self, name: String, value: String):
        """Add or replace one header on every request from now on."""
        var lower = String(name.lower())
        for i in range(len(self.per_request)):
            var existing = self.per_request[i]
            if String(String(existing[0]).lower()) == lower:
                self.per_request[i] = Tuple[String, String](existing[0], value)
                return
        self.per_request.append(Tuple[String, String](name, value))

    def drop_request_header(mut self, name: String):
        """Remove a header set by :meth:`set_request_header` (no-op if absent)."""
        var lower = String(name.lower())
        var keep = List[Tuple[String, String]]()
        for i in range(len(self.per_request)):
            var existing = self.per_request[i]
            if String(String(existing[0]).lower()) != lower:
                keep.append(existing)
        self.per_request = keep^

    def _dial(mut self) raises:
        """Open a fresh stream (closes any stale one first)."""
        var parts = _split_base_url(self.base_url)
        self.host = String(parts[0])
        self.port = UInt16(parts[1])
        if self.stream^:
            var stale = self.stream.take()^
            stale.close()
        var s = TcpStream.connect(self.host, self.port, self.timeout_ms)
        s.set_recv_timeout(self.timeout_ms)
        self.stream = Optional[TcpStream](s^)

    def request(
        mut self,
        method: String,
        url: String,
        extra_headers: List[Tuple[String, String]],
        body: List[UInt8],
    ) raises -> Response:
        """Send one HTTP/1.1 exchange; keep the socket for the next one.

        ``url`` is the absolute form (``http://host:port/count``) — the
        same shape the policy layer already passes; the request line
        carries only the path and the ``Host`` header comes from the
        connection's authority.  ``extra_headers`` rides this call only;
        :attr:`per_request` headers ride every call.  A write failure on
        a reused stream is retried once on a fresh dial — the classic
        "server closed the idle connection" race.
        """
        var path = _split_base_url(url)[2]
        var reconnects = 0
        while True:
            if not (self.stream^):
                self._dial()
            var wire = method + " " + path + " HTTP/1.1\r\n"
            wire += "Host: " + self.host + ":" + String(Int(self.port)) + "\r\n"
            wire += "Connection: keep-alive\r\n"
            if len(body) > 0:
                wire += "Content-Length: " + String(Int(len(body))) + "\r\n"
            for i in range(len(extra_headers)):
                wire += extra_headers[i][0] + ": " + extra_headers[i][1] + "\r\n"
            for i in range(len(self.per_request)):
                var kv = self.per_request[i]
                wire += kv[0] + ": " + kv[1] + "\r\n"
            wire += "\r\n"
            var payload = _str_to_bytes(wire)^
            for i in range(len(body)):
                payload.append(body[i])
            var s = self.stream.take()^
            var write_failed = False
            try:
                s.write_all(payload^)
            except:
                write_failed = True
            if write_failed:
                s.close()
                reconnects += 1
                if reconnects > 1:
                    raise Error(
                        "keep-alive request: dial+write failed twice for "
                        + self.host + ":" + String(Int(self.port))
                    )
                continue
            var close_conn = False
            var resp = self._read_response(method, s, close_conn)
            # server-close bookkeeping: keep the stream unless the server
            # said it is done with it (Connection: close) or framed the
            # reply by EOF
            if close_conn:
                s.close()
                self.stream = Optional[TcpStream](None)
            else:
                self.stream = Optional[TcpStream](s^)
            return resp^

    def _read_response(
        mut self,
        method: String,
        mut s: TcpStream,
        mut close_conn: Bool,
    ) raises -> Response:
        """Read one reply off ``s`` into a flare ``Response``.

        ``close_conn`` is set True when the connection must not be reused
        (server said ``Connection: close``, or framed the reply by EOF,
        or sent no framing at all).  On a protocol error the stream is
        closed here before raising.
        """
        var no_body = method == "HEAD"
        var buf = List[UInt8]()
        var eof = False
        var bufp = unsafe_alloc[UInt8](_READ_CHUNK)
        while True:
            if _reply_complete(buf, no_body):
                # 1xx replies (100 Continue, 103 Early Hints) are interim —
                # RFC 9110: they never terminate request/response exchange.
                # If we returned one, the real reply would stay in the
                # connection and desync every later request on it.  101 is
                # the exception: it terminates the HTTP exchange (the
                # protocol is switching underneath us).
                var probe_end = _find_bytes(buf, _crlfcrlf())
                if probe_end >= 0:
                    var interim = _status_of_head(
                        _slice_text(buf, 0, probe_end)
                    )
                    if interim >= 100 and interim < 200 and interim != 101:
                        # The final reply often arrives in the same TCP
                        # segment — drop only through the interim head
                        # block, keep whatever follows it.
                        var keep = List[UInt8]()
                        for i in range(probe_end + 4, len(buf)):
                            keep.append(buf[i])
                        buf = keep^
                        continue
                break
            var n = s.read(bufp, _READ_CHUNK)
            if n <= 0:
                eof = True
                break
            for i in range(n):
                buf.append(bufp.unsafe_offset(i)[])
        bufp.unsafe_free()

        var header_end = _find_bytes(buf, _crlfcrlf())
        if header_end < 0:
            s.close()
            raise Error(
                "keep-alive response: no header terminator from "
                + self.host + ":" + String(Int(self.port))
            )
        var head = _slice_text(buf, 0, header_end)
        var lines = head.split("\r\n")
        # status line: "HTTP/1.1 200 OK"
        var status = _status_of_head(head)
        var reason = ""
        if len(lines) > 0:
            var sl = String(lines[0])
            var sp1 = sl.find(" ")
            if sp1 > 0:
                var rest = String(sl[byte=sp1 + 1:])
                var sp2 = rest.find(" ")
                if sp2 > 0:
                    reason = String(rest[byte=sp2 + 1:])
        var resp = Response(
            status=status, reason=reason, body=List[UInt8](),
            version="HTTP/1.1",
        )
        for i in range(1, len(lines)):
            var line = String(lines[i])
            var colon = line.find(":")
            if colon <= 0:
                continue
            var name = String(String(line[byte=0:colon]).strip())
            var value = String(String(line[byte=colon + 1:]).strip())
            # append, not set: repeated headers are legal and load-bearing
            # (``Set-Cookie`` above all — a login reply sets several and
            # ``set`` would leave only the last one).  ``get`` still
            # returns the first value, so singleton headers read as
            # before; ``get_all`` sees every one (408 轮).
            resp.headers.append(name, value)

        var head_lower = head.lower()
        var chunked = (
            head_lower.find("transfer-encoding:") >= 0
            and head_lower.find("chunked") >= 0
        )
        if no_body or _status_forbids_body(status):
            pass
        elif chunked:
            var decoded = _decode_chunked(buf, header_end)
            for i in range(len(decoded)):
                resp.body.append(decoded[i])
        else:
            var cl_text = _header_value_in(buf, header_end, "content-length")
            if cl_text != "":
                var want = _parse_int_or_zero(cl_text)
                var stop = header_end + 4 + want
                if stop > len(buf):
                    stop = len(buf)
                for i in range(header_end + 4, stop):
                    resp.body.append(buf[i])
            elif eof:
                # EOF-delimited: everything after the head block is body
                for i in range(header_end + 4, len(buf)):
                    resp.body.append(buf[i])
            else:
                # no framing at all and the socket is still open — the
                # server neither framed nor closed; treat as empty and
                # drop the connection (safe: reuse would be ambiguous)
                close_conn = True
                return resp^
        if eof:
            close_conn = True
        elif status == 101:
            # Switching Protocols: HTTP ends here, another protocol takes
            # the socket — never offer it back to the pool.
            close_conn = True
        else:
            # HeaderMap.get returns "" for an absent header
            var val = resp.headers.get("Connection")
            if String(val.strip().lower()) == "close":
                close_conn = True
        return resp^

    def close(mut self):
        """Drop the cached stream (the next ``request`` re-dials)."""
        if self.stream^:
            var s = self.stream.take()^
            s.close()
        self.stream = Optional[TcpStream](None)
