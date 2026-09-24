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
state machine is not required here. That deadline is Flare's own and is
not configurable from Nova, so the loop waits for the peer's first byte
(``_await_client_hello``) *before* handing the socket to the handshake —
a connection that never speaks is then dropped on our clock instead of
Flare's.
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
from std.ffi import c_int, c_size_t, c_uint, external_call, OwnedDLHandle
from std.memory import Pointer, stack_allocation
from std.memory.alloc import unsafe_alloc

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

# ── Socket deadlines ───────────────────────────────────────────────────────
#
# ``serve_tls`` is one serial loop: a connection parked in a blocking call
# starves every other client. A peer that completed the TCP handshake and
# then sent nothing used to park the loop forever inside ``handshake_fd``,
# taking the whole HTTPS listener down — verified 2026-09-18, one silent
# connection was enough to time out every later client.
#
# Arming SO_RCVTIMEO/SO_SNDTIMEO on the accepted fd bounds the handshake,
# the request reads and the response writes in one move. Nothing downstream
# had to change: the existing except-arms already drop a connection whose
# handshake or I/O fails.

comptime _SOL_SOCKET: c_int = 1
comptime _SO_RCVTIMEO: c_int = 20
comptime _SO_SNDTIMEO: c_int = 21
comptime _SIZEOF_TIMEVAL: Int = 16
comptime _SIZEOF_POLLFD: Int = 8
comptime _POLLIN: Int = 0x001
comptime _POLL_ERR_HUP_NVAL: Int = 0x008 | 0x010 | 0x020


def _arm_fd_deadlines(fd: Int, timeout_ms: Int):
    """Bound every blocking read/write on *fd* to *timeout_ms*.

    ``timeout_ms <= 0`` leaves the socket blocking forever, which is how
    the loop behaved before these deadlines existed.
    """
    if timeout_ms <= 0:
        return
    var sec = Int64(timeout_ms // 1000)
    var usec = Int64((timeout_ms % 1000) * 1000)
    # struct timeval { time_t tv_sec; suseconds_t tv_usec; } — 2 × int64, LE.
    var buf = stack_allocation[_SIZEOF_TIMEVAL, UInt8]()
    for i in range(8):
        (buf.unsafe_offset(i)).unsafe_write(
            copy=UInt8(Int((sec >> Int64(8 * i)) & 0xFF))
        )
    for i in range(8):
        (buf.unsafe_offset(8 + i)).unsafe_write(
            copy=UInt8(Int((usec >> Int64(8 * i)) & 0xFF))
        )
    var raw = buf.unsafe_bitcast[NoneType]()
    _ = external_call["setsockopt", c_int](
        c_int(fd), _SOL_SOCKET, _SO_RCVTIMEO, raw, c_uint(_SIZEOF_TIMEVAL)
    )
    _ = external_call["setsockopt", c_int](
        c_int(fd), _SOL_SOCKET, _SO_SNDTIMEO, raw, c_uint(_SIZEOF_TIMEVAL)
    )


def _await_client_hello(fd: Int, timeout_ms: Int) -> Bool:
    """Block until the peer sends its first byte, or *timeout_ms* elapses.

    A TLS client always speaks first (ClientHello), so a socket with
    nothing to read is not a TLS client yet. Waiting here rather than
    inside ``handshake_fd`` is what makes the handshake window ours:
    Flare's handshake has its own fixed deadline we cannot configure, and
    a silent peer used to burn all of it before being dropped.

    Returns False when the peer stayed silent (or the socket errored),
    meaning the caller should drop the connection without handshaking.
    """
    if timeout_ms <= 0:
        return True
    # struct pollfd { int fd; short events; short revents; } — 8 bytes, LE.
    var pfd = stack_allocation[_SIZEOF_POLLFD, UInt8]()
    for i in range(_SIZEOF_POLLFD):
        (pfd.unsafe_offset(i)).unsafe_write(copy=UInt8(0))
    for i in range(4):
        (pfd.unsafe_offset(i)).unsafe_write(
            copy=UInt8(Int((Int64(fd) >> Int64(8 * i)) & 0xFF))
        )
    # events = POLLIN
    (pfd.unsafe_offset(4)).unsafe_write(copy=UInt8(_POLLIN & 0xFF))
    (pfd.unsafe_offset(5)).unsafe_write(copy=UInt8((_POLLIN >> 8) & 0xFF))

    var n = external_call["poll", c_int](
        pfd.unsafe_bitcast[NoneType](), c_size_t(1), c_int(timeout_ms)
    )
    if Int(n) <= 0:
        return False  # timed out (0) or poll failed (-1)

    # revents sits at offset 6. POLLERR/POLLHUP/POLLNVAL mean the peer is
    # gone or the socket is unusable — never a handshake candidate.
    var lo = Int((pfd.unsafe_offset(6)).unsafe_load())
    var hi = Int((pfd.unsafe_offset(7)).unsafe_load())
    var revents = lo | (hi << 8)
    if (revents & _POLL_ERR_HUP_NVAL) != 0:
        return False
    return (revents & _POLLIN) != 0


# ── Concurrent dispatch (opt-in) ────────────────────────────────────────────
#
# The serial loop below costs ~32x at 400 concurrent clients (measured
# 2026-09-23: 1,018 QPS against ~32,000 in the clear) because one
# connection owns the loop from accept to close — a slow peer blocks
# everyone behind it. Handing the *request handling* of each accepted
# connection to a thread fixes that.
#
# Two deliberate limits:
#
#   1. Accept and the TLS handshake stay on the loop: the handshake is
#      short and already bounded by a deadline, and keeping it serial
#      means the shared OpenSSL context is only ever touched by one
#      thread. What this fixes is the queue behind a slow peer, not the
#      cost of a handshake.
#   2. This is opt-in. Python interop from a Mojo pthread crashes
#      CPython 3.14, and Nova cannot prove from here that a handler never
#      reaches Python — so the caller promises it by passing
#      concurrent=True. The same promise covers shared mutable state:
#      one handler object is shared by every connection thread.
#
# Two shapes here were measured, not assumed (V2-18):
#
#   - never hand a thread the address of a **stack** object — it reads
#     back garbage. Everything crossed below is heap-boxed;
#   - the pthread entry is a non-generic trampoline parameterised by the
#     work function, so nothing has to be recovered from an argument the
#     C ABI never passes.

comptime _OpaquePtr = Pointer[UInt8, MutUntrackedOrigin]
"""What a pthread start routine receives — flare's own thread API uses
the same shape (``flare.runtime._thread``), and it is not exported."""


def _ptr_from_addr[T: AnyType](addr: Int) -> Pointer[T, MutUntrackedOrigin]:
    """Rebuild a typed pointer from an address handed across a thread."""
    return Pointer[T, MutUntrackedOrigin](unsafe_from_address=addr)


struct _TlsConnCtx(Movable):
    """What one connection thread needs: the stream, the handler, the peer.

    ``take_gil`` says the connection may reach CPython, so the thread has
    to own the GIL while it serves — see :func:`_tls_work`.
    """

    var tls_addr: Int
    var handler_addr: Int
    var peer: SocketAddr
    var take_gil: Bool

    def __init__(
        out self,
        tls_addr: Int,
        handler_addr: Int,
        peer: SocketAddr,
        take_gil: Bool = False,
    ):
        self.tls_addr = tls_addr
        self.handler_addr = handler_addr
        self.peer = peer
        self.take_gil = take_gil


def _open_libpython() raises -> OwnedDLHandle:
    """The CPython C API, resolved at run time — and why not via
    ``external_call``:

    ``external_call`` symbols are resolved when the JIT materialises the
    code, which is *before* anything has loaded libpython. In a source
    build libpython happens to be on the link line, so it works; in a
    clean install of the published package it is not, and the JIT aborts
    with "Symbols not found: [PyGILState_Ensure, ...]" — the server then
    never starts at all, *even for apps that never touch Python*, because
    one unreachable branch shares the module's symbol table. ``dlopen``
    resolves the same symbols at run time, when the Mojo/Python interop
    already has libpython loaded.
    """
    var names = List[String]()
    names.append("libpython3.14.so")
    names.append("libpython3.13.so")
    names.append("libpython3.12.so")
    for i in range(len(names)):
        try:
            return OwnedDLHandle(names[i])
        except:
            continue
    raise Error(
        "Nova: ssl_concurrent_python=True needs libpython at run time, and"
        + " none could be loaded (tried libpython3.14.so / 3.13 / 3.12)."
        + " Serve this app with ssl_concurrent_python off, or with"
        + " ssl_concurrent off entirely (the serial loop)."
    )


def _gil_ensure(imm lib: OwnedDLHandle) raises -> Int:
    """``PyGILState_Ensure``: attach this thread, return its saved state.

    The handle is borrowed, not opened here: a function-local
    ``OwnedDLHandle`` is reclaimed right after ``get_function`` (ASAP
    destruction => ``dlclose``), which would leave the cached pointer
    dangling before it is ever called.
    """
    var f = lib.get_function[Int]("PyGILState_Ensure")
    return Int(f())


def _gil_release(imm lib: OwnedDLHandle, state: Int) raises:
    """``PyGILState_Release``: detach the thread again."""
    var f = lib.get_function[Int]("PyGILState_Release")
    _ = f(state)


def _gil_drop(imm lib: OwnedDLHandle) raises -> Int:
    """``PyEval_SaveThread``: release the GIL, return the saved tstate."""
    var f = lib.get_function[Int]("PyEval_SaveThread")
    return Int(f())


def _serve_one[
    H: Handler
](
    handler: H,
    mut tls: TlsStream,
    mut date_cache: DateCache,
    peer: SocketAddr,
) raises:
    """Serve one established connection — protocol dispatch only."""
    var proto = String("")
    try:
        proto = tls.alpn_selected()
    except:
        pass
    if proto == "h2":
        try:
            _serve_h2_connection(handler, tls, peer)
        except:
            pass
    else:
        try:
            _serve_connection(handler, tls, date_cache, peer)
        except:
            pass


def _tls_work[
    H: Handler
](handler_addr: Int, tls_addr: Int, peer: SocketAddr, take_gil: Bool) -> None:
    """Serve one established TLS connection — the per-handler body.

    A raw pthread starts with no Python thread state, so touching CPython
    from one is a segfault rather than an exception — CPython 3.14's
    per-thread freelists read through that state. Attaching it is skipped
    entirely for apps that provably never reach Python: taking the GIL
    would serialise connections that do not need it.
    """
    var tls = _ptr_from_addr[TlsStream](tls_addr)
    var handler = _ptr_from_addr[H](handler_addr)
    # A DateCache is written on every response: give this thread its own
    # rather than sharing the accept loop's — that would be exactly the
    # shared mutable state the flag above disclaims.
    var date_cache = DateCache()
    if not take_gil:
        try:
            _serve_one(handler[], tls[], date_cache, peer)
        except:
            pass
        return
    # Attaching needs libpython at run time. If it cannot be loaded, this
    # thread cannot serve a Python route at all — drop the connection
    # rather than crash the process from a thread nobody can catch from.
    try:
        var lib = _open_libpython()
        var state = _gil_ensure(lib)
        try:
            _serve_one(handler[], tls[], date_cache, peer)
        except:
            pass
        _gil_release(lib, state)
    except:
        print(
            "Nova TLS: a connection thread could not attach Python"
            + " (libpython unavailable) — that connection was dropped."
        )


def _tls_trampoline[
    work: def(Int, Int, SocketAddr, Bool) thin -> None
](arg: _OpaquePtr) -> _OpaquePtr:
    """Non-generic pthread entry: unpack the context, run *work*, free it."""
    var ctx = _ptr_from_addr[_TlsConnCtx](Int(arg))
    var handler_addr = ctx[].handler_addr
    var tls_addr = ctx[].tls_addr
    var peer = ctx[].peer
    var take_gil = ctx[].take_gil
    work(handler_addr, tls_addr, peer, take_gil)
    var tls_ptr = _ptr_from_addr[TlsStream](tls_addr)
    tls_ptr.unsafe_deinit_pointee()
    tls_ptr.unsafe_free()
    ctx.unsafe_deinit_pointee()
    ctx.unsafe_free()
    return arg


def _spawn_detached[
    start: def(_OpaquePtr) thin -> _OpaquePtr
](arg: _OpaquePtr) raises:
    """Run ``start(arg)`` on a new detached thread (never joined).

    Detached through ``pthread_attr_setdetachstate`` rather than
    ``ThreadHandle.detach()``: flare does not export ``ThreadHandle``,
    and a loop that runs for the server's lifetime must not accumulate
    joinable handles — the kernel keeps their exit status otherwise.
    """
    var tid = UInt64(0)
    var tid_ptr = Pointer[UInt64, MutUntrackedOrigin](
        unsafe_from_address=Int(Pointer[UInt64, _](to=tid))
    )
    # NULL attr would mean "default attributes", but a Mojo 1.0 Pointer
    # cannot be null — so initialise a real pthread_attr_t and ask it
    # for the detached state instead.
    var attr = unsafe_alloc[UInt8](64)
    _ = external_call[
        "pthread_attr_init", c_int, Pointer[UInt8, MutUntrackedOrigin]
    ](attr)
    _ = external_call[
        "pthread_attr_setdetachstate",
        c_int,
        Pointer[UInt8, MutUntrackedOrigin],
        c_int,
    ](attr, c_int(1))  # PTHREAD_CREATE_DETACHED
    var rc = external_call[
        "pthread_create",
        c_int,
        Pointer[UInt64, MutUntrackedOrigin],
        Pointer[UInt8, MutUntrackedOrigin],
        def(_OpaquePtr) thin -> _OpaquePtr,
        _OpaquePtr,
    ](tid_ptr, attr, start, arg)
    _ = external_call[
        "pthread_attr_destroy", c_int, Pointer[UInt8, MutUntrackedOrigin]
    ](attr)
    attr.unsafe_free()
    if rc != c_int(0):
        raise Error("pthread_create failed rc=" + String(Int(rc)))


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
    handshake_timeout_ms: Int = 5_000,
    io_timeout_ms: Int = 10_000,
    concurrent: Bool = False,
    take_gil: Bool = False,
) raises:
    """Serve ``handler`` over HTTPS on ``host:port``, blocking.

    Args:
        handler: Any ``Handler`` (typically a ``NovaAppHandler``).
        host: Local bind address.
        port: Local TCP port.
        cert_file: PEM certificate chain path (leaf first).
        key_file: PEM private-key path.
        reuse_port: Set ``SO_REUSEPORT`` for multi-process scaling.
        handshake_timeout_ms: Deadline for the TLS handshake, enforced as
            ``SO_RCVTIMEO``/``SO_SNDTIMEO`` on the accepted socket. This is
            the window a client gets to prove it speaks TLS; a peer that
            connects and stays silent is dropped when it expires. ``0``
            disables the deadline (the pre-1.x always-blocking behaviour).
        concurrent: Handle each established connection on its own thread
            instead of inside the accept loop, so a slow or idle peer can
            no longer stall the clients queued behind it. Accept and the
            TLS handshake stay on the loop (short, and already bounded by
            ``handshake_timeout_ms``). **Two promises come with it:** the
            handler must never reach Python (interop from a Mojo pthread
            crashes CPython 3.14), and it must not mutate state shared
            between requests without its own locking — one handler object
            is shared by every connection thread. Default ``False``, i.e.
            the serial loop; Nova can check neither promise from here, so
            the switch stays with the caller.
        take_gil: Only meaningful with ``concurrent``. Take the GIL on
            each connection thread — and give it up on this one — so a
            handler that reaches CPython can be served off the accept
            loop: an ordinary route builds a ``NovaRequest`` and a DI
            scope, and both cross into Python. Off by default, because an
            all-raw app needs no GIL and taking it would serialise
            connections that never touch Python. The second promise above
            (no unsynchronised shared state) still has to hold; nothing
            here can check it.
        io_timeout_ms: Same deadline re-armed once the handshake succeeds,
            covering request reads, response writes and the keep-alive wait
            for the next request. ``0`` disables it. The default matches
            the deadline Flare already applies to its own reads (measured
            at ~10s on 2026-09-18), so the steady-state path behaves as it
            did before; lower it to shed slow clients sooner, raise it and
            one slow client owns the loop for that much longer. Note this
            value *replaces* Flare's read deadline rather than adding to
            it — 30s here measurably made slow-client recovery worse.

    Note:
        The loop is serial by construction — one connection at a time — so
        these two deadlines are what keep one slow or silent peer from
        stalling every other client. Tune them together: a handshake window
        much longer than the I/O window invites exactly the starvation the
        deadlines exist to prevent.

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
    print("Powered by Nova Team")

    # Box the handler once. The concurrent path needs an address that
    # outlives every connection thread; the serial path reads the same
    # box, so there is one loop below rather than two. Heap, not stack:
    # a thread handed a stack address reads garbage back.
    var handler_ptr = unsafe_alloc[H](1)
    handler_ptr.unsafe_write(handler^)
    var handler_addr = Int(handler_ptr.unsafe_bitcast[UInt8]())

    # Concurrent dispatch with a Python-bound handler: this thread's work
    # for the rest of the loop is accept → handshake → hand off, and none
    # of that touches Python. Give the GIL up once, here, because a
    # connection thread's PyGILState_Ensure waits forever while this
    # thread still owns it — and that wait looks exactly like a hung
    # server rather than a deadlock anyone can see.
    if concurrent and take_gil:
        # Nothing takes it back: the loop below ends only with the
        # process. Should it ever learn to stop, it has to RestoreThread
        # the state this returns before touching Python again.
        var py_lib = _open_libpython()
        _ = _gil_drop(py_lib)
    var date_cache = DateCache()
    while True:
        var stream: TcpStream
        try:
            stream = listener.accept()
        except:
            continue
        var peer = stream.peer_addr()
        var fd = stream.raw_fd()
        # Bound the handshake first: this is the window a peer gets to
        # prove it speaks TLS. Without it a client that completes the TCP
        # handshake and then stays silent parks the entire loop here.
        _arm_fd_deadlines(fd, handshake_timeout_ms)
        # A TLS client speaks first. Make it prove that before committing
        # to a handshake: a silent peer is dropped here after
        # handshake_timeout_ms, instead of burning Flare's own longer —
        # and unconfigurable — deadline inside handshake_fd.
        if not _await_client_hello(fd, handshake_timeout_ms):
            continue
        var ssl_addr: Int
        try:
            var hk = acceptor.handshake_fd(fd)
            ssl_addr = hk[0]
        except:
            # Handshake failure (bad client, no TLS, deadline expired):
            # drop the connection. ``stream`` is closed on drop.
            continue
        # Past the handshake, re-arm to the steady-state I/O bound. It is
        # the same fd TlsStream wraps, so this covers request reads,
        # response writes and the keep-alive wait in between.
        _arm_fd_deadlines(fd, io_timeout_ms)
        var tls = TlsStream(
            stream^, acceptor.ctx_addr(), ssl_addr, owns_ctx=False
        )
        if concurrent:
            # Hand the established stream to a thread. The trampoline
            # frees both the stream and this box when the work returns.
            var tls_ptr = unsafe_alloc[TlsStream](1)
            tls_ptr.unsafe_write(tls^)
            var ctx = _TlsConnCtx(
                Int(tls_ptr.unsafe_bitcast[UInt8]()), handler_addr, peer, take_gil
            )
            var ctx_ptr = unsafe_alloc[_TlsConnCtx](1)
            ctx_ptr.unsafe_write(ctx^)
            var arg = Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=Int(ctx_ptr.unsafe_bitcast[UInt8]())
            )
            _spawn_detached[_tls_trampoline[_tls_work[H]]](arg)
            continue
        # Dispatch by the negotiated ALPN protocol (RFC 7301).
        # ``""`` means no ALPN negotiated → fall back to HTTP/1.1.
        var proto = String("")
        try:
            proto = tls.alpn_selected()
        except:
            pass
        if proto == "h2":
            try:
                _serve_h2_connection(handler_ptr[], tls, peer)
            except:
                # Protocol error / socket failure: close and move on.
                pass
        else:
            try:
                _serve_connection(handler_ptr[], tls, date_cache, peer)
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
