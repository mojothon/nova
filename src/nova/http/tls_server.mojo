"""Nova server-side HTTPS/TLS + HTTP/2 support (PLAN.md #14 + #15).

``serve_tls`` runs a blocking TLS serve loop that wraps Flare's
:class:`TlsAcceptor` + :class:`TlsStream` and drives the SAME
``Handler`` pipeline (router + middleware + hooks) as the plain
``HttpServer.serve`` path — a Nova app behaves identically over HTTPS
with no code change beyond passing ``ssl_certfile`` / ``ssl_keyfile``
to :meth:`Nova.run`.

Protocol dispatch:
- ALPN advertises ``h2`` + ``http/1.1`` (RFC 7301). After the handshake
  the negotiated protocol decides the driver: ``h2`` connections are
  served by :class:`flare.http2.Http2Connection` — Flare's sans-I/O
  RFC 9113 driver — while everything else (``http/1.1`` or no ALPN)
  uses the HTTP/1.1 loop below.
- The HTTP/1.1 path reuses Flare's standalone ``_parse_http_request_bytes``
  (same code the reactor uses) and the reactor's ``serialize_response_into``,
  so the wire format is byte-identical to the plain-HTTP path.
- The HTTP/2 path feeds socket bytes into the driver, drains its outbox
  back to the wire, and dispatches every completed stream through the
  same ``handler.serve``. Buffered responses use the single-shot
  ``emit_response`` shape (JSON/HTML/text/error); responses carrying a
  ``body_stream`` (SSE / NDJSON / background producers) use the
  incremental path — ``begin_stream_response`` → per-chunk
  ``queue_stream_data`` (flow-control aware) → ``end_stream_response``
  — so h2 streaming is no longer limited to one buffered DATA frame.

Connection lifecycle: HTTP/1.1 keep-alive with ``Connection: close``
honoured; HTTP/2 exits on EOF, a peer GOAWAY, or a protocol error.
The *blocking* TLS handshake (``TlsAcceptor.handshake_fd``, monotonic-
clock deadline) means Flare's reactor-side ``STATE_TLS_HANDSHAKE``
state machine is not required here.
"""

from flare.net import SocketAddr
from flare.tcp import TcpListener, TcpStream
from flare.http import Request, Response
from flare.http.handler import Handler
from flare.tls import TlsAcceptor, TlsServerConfig, TlsStream
from flare.runtime.date_cache import DateCache
from flare.http._server.parse import _parse_http_request_bytes
from flare.http._reactor.write_path import serialize_response_into, build_error_response
from flare.http.cancel import Cancel
from flare.http2 import Http2Connection, Http2Config

from std.collections import List

from flare.http.wire import HeaderMap

# ── Tunables ────────────────────────────────────────────────────────────────


comptime _READ_CHUNK: Int = 8192
"""Bytes read per TLS read call while accumulating a request."""

comptime _MAX_REQUEST_BYTES: Int = 16 * 1024 * 1024
"""Hard cap on one buffered request (headers + body). Matches the
reactor's default ``max_body_size`` semantics; requests beyond this
are rejected with 431 / 413."""

comptime _MAX_HEADER_BYTES: Int = 8 * 1024
"""Header-section cap before ``_parse_http_request_bytes`` enforces
its own ``max_header_size`` (8192) — we reject early while buffering."""


# ── Serve loop ─────────────────────────────────────────────────────────────


def serve_tls[
    H: Handler
](
    var handler: H,
    host: String,
    port: Int,
    cert_file: String,
    key_file: String,
    reuse_port: Bool = False,
) raises:
    """Serve ``handler`` over HTTPS on ``host:port``, blocking.

    Args:
        handler: Any ``Handler`` (typically a ``NovaAppHandler``).
        host: Local bind address.
        port: Local TCP port.
        cert_file: PEM certificate chain path (leaf first).
        key_file: PEM private-key path.
        reuse_port: Set ``SO_REUSEPORT`` for multi-process scaling.

    Raises:
        Error: On cert/key load failure or listener bind failure.
    """
    var addr_str = host + ":" + String(port)
    var addr = SocketAddr.parse(addr_str)
    var listener = TcpListener.bind_with_options(addr, reuse_port=reuse_port)

    var alpn = List[String]()
    alpn.append("h2")
    alpn.append("http/1.1")
    var cfg = TlsServerConfig(cert_file=cert_file, key_file=key_file, alpn=alpn^)
    var acceptor = TlsAcceptor(cfg^)

    print("Nova Framework is running! (HTTPS/TLS, HTTP/1.1 + HTTP/2)")
    print("Listening on https://" + addr_str)
    if reuse_port:
        print("SO_REUSEPORT enabled — ready for multi-process scaling.")
    print("Powered by Flare Async I/O Engine")

    var date_cache = DateCache()
    while True:
        var stream: TcpStream
        try:
            stream = listener.accept()
        except:
            continue
        var peer = stream.peer_addr()
        var ssl_addr: Int
        try:
            var hk = acceptor.handshake_fd(stream.raw_fd())
            ssl_addr = hk[0]
        except:
            # Handshake failure (bad client, timeout): drop the
            # connection. ``stream`` is closed on drop.
            continue
        var tls = TlsStream(
            stream^, acceptor.ctx_addr(), ssl_addr, owns_ctx=False
        )
        # Dispatch by the negotiated ALPN protocol (RFC 7301).
        # ``""`` means no ALPN negotiated → fall back to HTTP/1.1.
        var proto = String("")
        try:
            proto = tls.alpn_selected()
        except:
            pass
        if proto == "h2":
            try:
                _serve_h2_connection(handler, tls, peer)
            except:
                # Protocol error / socket failure: close and move on.
                pass
        else:
            try:
                _serve_connection(handler, tls, date_cache, peer)
            except:
                # Per-connection fatal error: close and move on.
                pass


def _serve_connection[
    H: Handler
](
    handler: H,
    mut tls: TlsStream,
    mut date_cache: DateCache,
    peer: SocketAddr,
) raises:
    """Serve keep-alive requests on one TLS connection."""
    var read_buf = List[UInt8]()
    var write_buf = List[UInt8]()
    while True:
        read_buf.clear()
        try:
            _read_full_request(tls, read_buf)
        except:
            # EOF (client closed) or oversized request.
            return
        var req: Request
        try:
            req = _parse_http_request_bytes(
                Span[UInt8, _](read_buf), peer=peer
            )
        except:
            # Malformed request: 400 and close.
            try:
                var bad = build_error_response(400, "Bad Request")
                serialize_response_into(write_buf, date_cache, bad, False)
                _ = tls.write_all(Span[UInt8, _](write_buf))
            except:
                pass
            return
        var keep_alive = _keep_alive(req.headers, req.version)
        var resp = _safe_serve(handler, req)
        serialize_response_into(write_buf, date_cache, resp, keep_alive)
        try:
            _ = tls.write_all(Span[UInt8, _](write_buf))
        except:
            return
        if not keep_alive:
            return


def _safe_serve[H: Handler](handler: H, req: Request) -> Response:
    """Invoke ``handler.serve(req)``; map a raise to a 500."""
    try:
        return handler.serve(req)
    except:
        return build_error_response(500, "Internal Server Error")


# ── HTTP/2 (RFC 9113) ───────────────────────────────────────────────────────


def _serve_h2_connection[
    H: Handler
](
    handler: H,
    mut tls: TlsStream,
    peer: SocketAddr,
) raises:
    """Serve one HTTP/2 connection over the accepted TLS stream.

    Drives Flare's sans-I/O :class:`Http2Connection`: bytes read from
    the TLS stream go to ``feed``, the driver's outbox is drained back
    to the wire, and every completed stream is dispatched through the
    same ``handler.serve`` pipeline as the HTTP/1.1 path. Exits on EOF,
    a peer GOAWAY, or a protocol error (which propagates up to the
    accept loop and closes the connection).
    """
    # Modern clients (curl/nghttp2, Python ``hpack``, browsers) encode
    # HPACK header names/values with Huffman coding by default; Flare's
    # conservative ``Http2Config`` default disables the decoder, so we
    # explicitly enable it. Outbound stays raw (H=0) which every peer
    # must accept.
    var h2_cfg = Http2Config()
    h2_cfg.allow_huffman_decode = True
    var h2 = Http2Connection.with_config(h2_cfg^)
    var tmp = List[UInt8](capacity=_READ_CHUNK)
    tmp.resize(_READ_CHUNK, UInt8(0))
    while True:
        var n = tls.read(tmp.unsafe_ptr(), _READ_CHUNK)
        if n <= 0:
            return  # EOF: peer closed the connection
        h2.feed(Span[UInt8, _](unsafe_ptr=tmp.unsafe_ptr(), length=n))
        _flush_h2(tls, h2)
        var ids = h2.take_completed_streams()
        for i in range(len(ids)):
            var sid = ids[i]
            var req = h2.take_request(sid)
            req.peer = peer
            var resp = _safe_serve(handler, req)
            if resp.body_stream:
                # Streaming body (SSE / NDJSON / background producer):
                # serve incrementally — begin → per-chunk DATA → end.
                _serve_h2_stream_response(h2, tls, sid, resp^, tmp)
            else:
                h2.emit_response(sid, resp^)
        _flush_h2(tls, h2)
        if h2.goaway_received_flag():
            return  # peer asked us to stop; outbound already flushed


def _serve_h2_stream_response(
    mut h2: Http2Connection,
    mut tls: TlsStream,
    sid: Int,
    var resp: Response,
    mut tmp: List[UInt8],
) raises:
    """Serve one HTTP/2 stream with a streaming (chunked) body.

    Uses Flare's incremental h2 path instead of the single-shot
    ``emit_response``: ``begin_stream_response`` queues the leading
    HEADERS (no END_STREAM), each ``ChunkSource.next`` chunk is framed
    as DATA via ``queue_stream_data`` (respecting the connection / per-
    stream send windows), and ``end_stream_response`` closes the stream
    (with trailing HEADERS when the response carries trailers).

    When a chunk cannot be fully queued because the send window is
    exhausted, the loop reads inbound frames (WINDOW_UPDATE / GOAWAY)
    via :func:`_h2_pump` and retries — the stream stays open and flow
    control is respected.  A peer EOF or GOAWAY aborts the stream.
    """
    # Trailers must be captured before ``begin_stream_response`` moves
    # the response (RFC 9113 trailing HEADERS, e.g. gRPC ``grpc-status``).
    var trailers_k = List[String]()
    var trailers_v = List[String]()
    for i in range(len(resp.trailers._keys)):
        trailers_k.append(String(resp.trailers._keys[i]))
        trailers_v.append(String(resp.trailers._values[i]))

    var src = resp.body_stream.take()
    var cancel = Cancel.never()

    h2.begin_stream_response(sid, resp^)
    _flush_h2(tls, h2)

    while True:
        var maybe = src.next(cancel)
        if not maybe:
            break  # end-of-stream from the source
        var chunk = maybe.value().copy()
        if len(chunk) == 0:
            continue
        var sent = 0
        var total = len(chunk)
        while sent < total:
            var n = h2.queue_stream_data(
                sid,
                Span[UInt8, _](
                    unsafe_ptr=chunk.unsafe_ptr().unsafe_offset(sent), length=total - sent
                ),
            )
            _flush_h2(tls, h2)
            if n <= 0:
                # Send window exhausted — read inbound frames
                # (WINDOW_UPDATE / GOAWAY) before sending more.
                if not _h2_pump(h2, tls, tmp):
                    return  # peer closed the connection
                if h2.goaway_received_flag():
                    return  # peer asked us to stop
                continue
            sent += n

    h2.end_stream_response(sid, trailers_k, trailers_v)
    _flush_h2(tls, h2)


def _h2_pump(
    mut h2: Http2Connection,
    mut tls: TlsStream,
    mut tmp: List[UInt8],
) raises -> Bool:
    """Read one chunk of TLS input into the h2 driver; False on EOF."""
    var n = tls.read(tmp.unsafe_ptr(), len(tmp))
    if n <= 0:
        return False
    h2.feed(Span[UInt8, _](unsafe_ptr=tmp.unsafe_ptr(), length=n))
    _flush_h2(tls, h2)
    return True


def _flush_h2(mut tls: TlsStream, mut h2: Http2Connection) raises:
    """Write every queued outbound byte of the H2 driver to the wire."""
    var out = h2.drain()
    if len(out) > 0:
        _ = tls.write_all(Span[UInt8, _](out))


# ── Request accumulation ────────────────────────────────────────────────────


def _read_full_request(mut tls: TlsStream, mut buf: List[UInt8]) raises:
    """Read until one complete HTTP/1.1 request (headers + body) is
    buffered. Raises on EOF before a full request or on size caps."""
    var tmp = List[UInt8](capacity=_READ_CHUNK)
    tmp.resize(_READ_CHUNK, UInt8(0))
    while True:
        var n = tls.read(tmp.unsafe_ptr(), _READ_CHUNK)
        if n <= 0:
            raise Error("TLS read: connection closed")
        for i in range(n):
            buf.append(tmp[i])
        var headers_end = _find_headers_end(buf)
        if headers_end >= 0:
            if headers_end > _MAX_HEADER_BYTES:
                raise Error("request headers too large")
            var content_length = _scan_content_length(buf, headers_end)
            var total = headers_end + content_length
            if total > _MAX_REQUEST_BYTES:
                raise Error("request too large")
            if len(buf) >= total:
                return
        elif len(buf) > _MAX_HEADER_BYTES:
            raise Error("request headers too large")


def _find_headers_end(buf: List[UInt8]) -> Int:
    """Index just past the blank line ending the header section
    (``\\r\\n\\r\\n`` preferred, ``\\n\\n`` tolerated), or -1."""
    var n = len(buf)
    for i in range(n - 3):
        if (
            buf[i] == 13
            and buf[i + 1] == 10
            and buf[i + 2] == 13
            and buf[i + 3] == 10
        ):
            return i + 4
    for i in range(n - 1):
        if buf[i] == 10 and buf[i + 1] == 10:
            return i + 2
    return -1


def _scan_content_length(buf: List[UInt8], headers_end: Int) -> Int:
    """Parse ``Content-Length`` (case-insensitive) from the header
    section; 0 when absent."""
    var i = 0
    while i < headers_end:
        var line_end = i
        while line_end < headers_end and buf[line_end] != 10:
            line_end += 1
        var line_len = line_end - i
        if line_len >= 1 and buf[line_end - 1] == 13:
            line_len -= 1
        if _header_eq_lower(buf, i, line_len, "content-length:"):
            var val = 0
            var k = i + 14
            while k < i + line_len:
                var c = Int(buf[k])
                if c >= 48 and c <= 57:
                    val = val * 10 + (c - 48)
                k += 1
            return val
        i = line_end + 1
    return 0


def _header_eq_lower(buf: List[UInt8], start: Int, n: Int, pat: String) -> Bool:
    """Case-insensitive byte compare of ``pat`` against ``buf[start:start+n]``."""
    if n < pat.byte_length():
        return False
    var pb = pat.as_bytes()
    for j in range(pat.byte_length()):
        var c = Int(buf[start + j])
        if c >= 65 and c <= 90:
            c += 32
        if c != Int(pb[j]):
            return False
    return True


# ── Keep-alive ──────────────────────────────────────────────────────────────


def _keep_alive(headers: HeaderMap, version: String) -> Bool:
    """RFC 7230 §6.3 keep-alive decision from version + Connection."""
    var conn = _lower(headers.get("connection"))
    if version == "HTTP/1.1":
        return conn.find("close") < 0
    return conn.find("keep-alive") >= 0


def _lower(s: String) -> String:
    """Lowercase ASCII copy (header values are ASCII in practice)."""
    var out = String(capacity=s.byte_length())
    for b in s.as_bytes():
        var c = Int(b)
        if c >= 65 and c <= 90:
            out += chr(c + 32)
        else:
            out += chr(c)
    return out^
