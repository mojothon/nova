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
The *blocking* TLS handshake is driven by Nova (``_handshake_until``
over Flare's ``server_ssl_*`` FFI) rather than by
``TlsAcceptor.handshake_fd``: the latter restarts its own timeout at
every call, so a peer that trickles bytes could outlive the budget
promised at accept time, and per-connection budgets would need a
*shared* config mutated from every thread. Nova's loop keeps one
absolute deadline from accept, re-arming the socket to whatever is left
before each drive; Flare's reactor-side ``STATE_TLS_HANDSHAKE`` state
machine is still not required. The loop also waits for the peer's first
byte (``_await_client_hello``) *before* handshaking — a connection that
never speaks is dropped without ever reaching OpenSSL.
"""

from flare.net import SocketAddr
from flare.tcp import TcpListener, TcpStream
from flare.http import Request, Response
from flare.http.handler import Handler
from flare.tls import TlsAcceptor, TlsServerConfig, TlsStream
from flare.tls._server_ffi import (
    server_ssl_new_accept,
    server_ssl_do_handshake,
    server_ssl_free,
)
from flare.runtime._libc_time import libc_nanosleep_ms
from flare.runtime.date_cache import DateCache
from flare.http._server.parse import _parse_http_request_bytes
from flare.http._reactor.write_path import (
    serialize_response_into,
    build_error_response,
)
from flare.http.cancel import Cancel
from flare.http2 import Http2Connection, Http2Config

from std.atomic import Atomic, Ordering
from std.collections import List
from std.ffi import c_int, c_uint, external_call, OwnedDLHandle
from std.memory import Pointer, stack_allocation
from std.memory.alloc import unsafe_alloc

from flare.http.wire import HeaderMap
from nova.core.clock import monotonic_ms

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
    inside a handshake call is what makes the handshake window ours: a
    silent peer is dropped without ever reaching OpenSSL, and the budget
    it did not spend stays available to the drive that follows.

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

    # Signature note: flare/tcp/stream.mojo declares poll as
    # (pointer, unsigned int, int) -> int in this same compilation unit,
    # and external_call symbols are unified by name — a c_size_t second
    # argument here used to collide with flare's 32-bit nfds and abort
    # the whole build with "conflicting signature" (measured 351 轮).
    var n = external_call["poll", c_int](
        pfd.unsafe_bitcast[NoneType](), c_uint(1), c_int(timeout_ms)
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
# everyone behind it. Handing the handshake and request handling of each
# accepted connection to a bounded worker thread fixes that.
#
# This remains opt-in. Python interop from a Mojo pthread crashes
# CPython 3.14, and Nova cannot prove from here that a handler never
# reaches Python — so the caller promises it by passing concurrent=True.
# The same promise covers shared mutable state: one handler object is
# shared by every connection thread.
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


def _counter_add(addr: Int, delta: Int64) -> Int64:
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=addr)
    return Int64(
        Atomic[Int].fetch_add[ordering=Ordering.ACQUIRE_RELEASE](p, Int(delta))
    )


def _hello_budget(handshake_timeout_ms: Int, hello_timeout_ms: Int) -> Int:
    """How long a peer gets to send its first byte, from accept.

    A TLS client always speaks first, so a connection that has said
    nothing is not a TLS client yet — but the wait for that first byte
    costs a thread *and* an admission slot for as long as it runs. Left
    to the handshake budget (5 s by default) ``max_in_flight`` silent
    sockets are enough to refuse every legitimate client for that whole
    window: two silent peers against ``max_in_flight=2`` did exactly
    that (measured). The wait gets its own much shorter budget, and the
    rest of the handshake budget is still there for the ``SSL_accept``
    drive once the peer has spoken.

    ``0`` from either side means "no separate cap" — the wait then
    shares the handshake budget, which is how this behaved before.
    """
    if handshake_timeout_ms <= 0 or hello_timeout_ms <= 0:
        return handshake_timeout_ms
    if handshake_timeout_ms < hello_timeout_ms:
        return handshake_timeout_ms
    return hello_timeout_ms


def _remaining_ms(deadline_ms: Int64, disabled_value: Int) -> Int:
    """Milliseconds left on an absolute deadline; 0 keeps deadlines disabled."""
    if disabled_value <= 0:
        return 0
    var remaining = deadline_ms - Int64(monotonic_ms())
    if remaining <= 0:
        return -1
    return Int(remaining)


def _arm_remaining(fd: Int, deadline_ms: Int64, enabled: Int) raises:
    var remaining = _remaining_ms(deadline_ms, enabled)
    if remaining < 0:
        raise Error("TLS connection deadline expired")
    _arm_fd_deadlines(fd, remaining)


def _write_until(
    mut tls: TlsStream, data: Span[UInt8, _], deadline_ms: Int64, enabled: Int
) raises:
    var sent = 0
    while sent < len(data):
        _arm_remaining(tls.raw_fd(), deadline_ms, enabled)
        var n = tls.write(
            Span[UInt8, _](
                unsafe_ptr=data.unsafe_ptr().unsafe_offset(sent),
                length=len(data) - sent,
            )
        )
        if n <= 0:
            raise Error("TLS write made no progress")
        sent += n


def _handshake_until(
    mut acceptor: TlsAcceptor, fd: Int, deadline_ms: Int64, enabled: Int
) raises -> Int:
    """Drive SSL_accept against one absolute deadline without mutating config.
    """
    var ssl_addr = server_ssl_new_accept(acceptor._ctx, fd)
    if ssl_addr == 0:
        raise Error("flare_ssl_new_accept failed")
    # The loop records *why* it stopped instead of re-raising from an
    # ``except``: a bare ``raise`` in this function makes `mojo precompile`
    # segfault (measured, Mojo 1.0.0 — with and without a binding), and
    # precompile is what a package build runs.  Recording it also keeps one
    # cleanup path: the fd flags are restored and the SSL object freed on
    # every exit, not only on the ones that remember to.
    var failure = ""
    while True:
        var remaining = _remaining_ms(deadline_ms, enabled)
        if remaining < 0:
            failure = "TLS handshake timed out"
            break
        # Blocking drive, bounded by what is left of the deadline: the
        # socket timeout fires first, OpenSSL reports WANT_READ, and the
        # loop top then sees an empty budget. Nothing here spins while a
        # peer stalls — a stalled handshake costs one thread, not CPU.
        _arm_fd_deadlines(fd, remaining)
        var rc: Int
        try:
            rc = server_ssl_do_handshake(acceptor._ctx, ssl_addr)
        except e:
            failure = "TLS handshake error: " + String(e)
            break
        if rc == 0:
            break
        if rc < 0:
            failure = "TLS handshake failed"
            break
        # WANT_* after the socket timeout fired: yield, then let the loop
        # top decide whether any budget is left.
        _ = libc_nanosleep_ms(1)
    if failure != "":
        server_ssl_free(acceptor._ctx, ssl_addr)
        raise Error(failure)
    return ssl_addr


struct _TlsConnCtx(Movable):
    """One concurrent connection, including its pre-handshake TCP stream."""

    var stream: Optional[TcpStream]
    var handler_addr: Int
    var acceptor_addr: Int
    var peer: SocketAddr
    var take_gil: Bool
    var handshake_timeout_ms: Int
    var hello_budget_ms: Int
    var io_timeout_ms: Int
    var accepted_at_ms: Int64
    var in_flight_addr: Int

    def __init__(
        out self,
        var stream: TcpStream,
        handler_addr: Int,
        acceptor_addr: Int,
        peer: SocketAddr,
        take_gil: Bool,
        handshake_timeout_ms: Int,
        hello_budget_ms: Int,
        io_timeout_ms: Int,
        accepted_at_ms: Int64,
        in_flight_addr: Int,
    ):
        self.stream = Optional(stream^)
        self.handler_addr = handler_addr
        self.acceptor_addr = acceptor_addr
        self.peer = peer
        self.take_gil = take_gil
        self.handshake_timeout_ms = handshake_timeout_ms
        self.hello_budget_ms = hello_budget_ms
        self.io_timeout_ms = io_timeout_ms
        self.accepted_at_ms = accepted_at_ms
        self.in_flight_addr = in_flight_addr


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
    io_deadline_ms: Int64 = 0,
    io_timeout_ms: Int = 0,
) raises:
    """Serve one established connection — protocol dispatch only."""
    var proto = String("")
    try:
        proto = tls.alpn_selected()
    except:
        pass
    if proto == "h2":
        try:
            _serve_h2_connection(
                handler, tls, peer, io_deadline_ms, io_timeout_ms
            )
        except e:
            # One diagnostic line, not silence. This arm used to be
            # ``except: pass``, and that hid a real interop bug for as long
            # as it existed: a client whose HEADERS frame carried the
            # PRIORITY flag got its connection dropped with zero bytes back
            # and nothing in the log (flare 0.3.1 decodes the 5-byte
            # priority prefix as HPACK). The client sees a hang, the server
            # sees nothing — undebuggable from either side. Serving still
            # stops for this connection; only the trace is new.
            print("[nova] h2 connection error: " + String(e))
    else:
        try:
            _serve_connection(
                handler, tls, date_cache, peer, io_deadline_ms, io_timeout_ms
            )
        except e:
            # Same reasoning as the h2 arm above: an interop bug hid
            # here as ``except: pass`` once already. The client sees a
            # hang, the server saw nothing — undebuggable from either
            # side. Serving still stops for this connection.
            print("[nova] h1 connection error: " + String(e))


def _tls_work[H: Handler](ctx_addr: Int) -> None:
    """Handshake and serve one connection entirely off the accept loop."""
    var ctx = _ptr_from_addr[_TlsConnCtx](ctx_addr)
    var stream = ctx[].stream.take()
    var fd = stream.raw_fd()
    var handshake_deadline = Int64(ctx[].accepted_at_ms) + Int64(
        ctx[].handshake_timeout_ms
    )
    # The wait for the first byte has its own, shorter budget — see
    # ``_hello_budget``: a peer that never speaks must not hold this
    # connection's thread (and its admission slot) for the whole
    # handshake window.
    var hello_deadline = Int64(ctx[].accepted_at_ms) + Int64(
        ctx[].hello_budget_ms
    )
    var remaining = _remaining_ms(hello_deadline, ctx[].hello_budget_ms)
    if remaining < 0:
        return
    _arm_fd_deadlines(fd, remaining)
    if not _await_client_hello(fd, remaining):
        return

    var acceptor = _ptr_from_addr[TlsAcceptor](ctx[].acceptor_addr)
    var ssl_addr: Int
    try:
        ssl_addr = _handshake_until(
            acceptor[], fd, handshake_deadline, ctx[].handshake_timeout_ms
        )
    except:
        return

    remaining = _remaining_ms(handshake_deadline, ctx[].handshake_timeout_ms)
    if remaining < 0:
        # TlsStream assumes ownership of ssl_addr, guaranteeing SSL_free.
        try:
            var expired = TlsStream(
                stream^, acceptor[].ctx_addr(), ssl_addr, owns_ctx=False
            )
        except:
            pass
        return

    var tls: TlsStream
    try:
        tls = TlsStream(
            stream^, acceptor[].ctx_addr(), ssl_addr, owns_ctx=False
        )
    except:
        return
    var io_deadline = Int64(monotonic_ms()) + Int64(ctx[].io_timeout_ms)
    remaining = _remaining_ms(io_deadline, ctx[].io_timeout_ms)
    if remaining < 0:
        return
    _arm_fd_deadlines(fd, remaining)

    var handler = _ptr_from_addr[H](ctx[].handler_addr)
    var date_cache = DateCache()
    if not ctx[].take_gil:
        try:
            _serve_one(
                handler[],
                tls,
                date_cache,
                ctx[].peer,
                io_deadline,
                ctx[].io_timeout_ms,
            )
        except e:
            print("[nova] connection error: " + String(e))
        return
    try:
        var lib = _open_libpython()
        var state = _gil_ensure(lib)
        try:
            _serve_one(
                handler[],
                tls,
                date_cache,
                ctx[].peer,
                io_deadline,
                ctx[].io_timeout_ms,
            )
        except e:
            print("[nova] connection error: " + String(e))
        _gil_release(lib, state)
    except:
        print(
            "Nova TLS: a connection thread could not attach Python"
            + " (libpython unavailable) — that connection was dropped."
        )


def _tls_trampoline[work: def(Int) thin -> None](arg: _OpaquePtr) -> _OpaquePtr:
    """Run the heap context, release its admission slot, then destroy it."""
    var ctx_ptr = _ptr_from_addr[_TlsConnCtx](Int(arg))
    var in_flight_addr = ctx_ptr[].in_flight_addr
    work(Int(arg))
    _ = _counter_add(in_flight_addr, -1)
    ctx_ptr.unsafe_deinit_pointee()
    ctx_ptr.unsafe_free()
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
    ](
        attr, c_int(1)
    )  # PTHREAD_CREATE_DETACHED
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
    hello_timeout_ms: Int = 1_000,
    concurrent: Bool = False,
    take_gil: Bool = False,
    max_in_flight: Int = 128,
) raises:
    """Serve ``handler`` over HTTPS on ``host:port``, blocking.

    Args:
        handler: Any ``Handler`` (typically a ``NovaAppHandler``).
        host: Local bind address.
        port: Local TCP port.
        cert_file: PEM certificate chain path (leaf first).
        key_file: PEM private-key path.
        reuse_port: Set ``SO_REUSEPORT`` for multi-process scaling.
        handshake_timeout_ms: One overall deadline for everything before
            the first application byte, measured from accept: waiting for
            the peer's first byte *and* the ``SSL_accept`` drive share it,
            and the socket timeout is re-armed to whatever is left before
            every drive. A peer that connects, stays silent, or trickles
            its ClientHello is dropped when it expires. ``0`` disables the
            deadline (the pre-1.x always-blocking behaviour).
        io_timeout_ms: One overall deadline for the connection once the
            handshake succeeds — request reads, response writes and the
            keep-alive wait in between all draw on it, and every blocking
            read/write is re-armed to what is left rather than getting a
            fresh window. ``0`` disables it.
        hello_timeout_ms: How long a peer gets, from accept, to send its
            first byte — the proof that it is a TLS client at all. It is
            a slice of ``handshake_timeout_ms``, not an addition to it:
            whatever is left when the first byte arrives is what the
            ``SSL_accept`` drive still gets. Waiting is what costs a
            thread and an admission slot, so this window is the one a
            silent peer can hold them for; ``0`` removes the separate
            cap and lets the wait share the handshake budget.
        concurrent: Handle each accepted connection, including its TLS
            handshake, on its own thread so a silent peer cannot stall
            clients queued behind it. **Two promises come with it:** the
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
        max_in_flight: Maximum concurrent accepted TLS connections,
            counted from accept until the connection closes and shared by
            the raw and Python lanes through one atomic counter. Excess
            connections are closed immediately. Must be positive when
            ``concurrent`` is enabled; defaults to a finite 128.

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

    # One budget for the wait, one for the drive — see ``_hello_budget``.
    var hello_budget_ms = _hello_budget(handshake_timeout_ms, hello_timeout_ms)

    var alpn = List[String]()
    alpn.append("h2")
    alpn.append("http/1.1")
    var cfg = TlsServerConfig(
        cert_file=cert_file,
        key_file=key_file,
        alpn=alpn^,
        handshake_timeout_ms=handshake_timeout_ms,
    )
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
    var in_flight = unsafe_alloc[Int64](1)
    in_flight[] = Int64(0)
    var in_flight_addr = Int(in_flight.unsafe_bitcast[UInt8]())
    if concurrent and max_in_flight <= 0:
        raise Error(
            "serve_tls: max_in_flight must be positive in concurrent mode"
        )
    while True:
        var stream: TcpStream
        try:
            stream = listener.accept()
        except:
            continue
        var accepted_at_ms = monotonic_ms()
        var peer = stream.peer_addr()
        var fd = stream.raw_fd()
        if concurrent:
            var previous = _counter_add(in_flight_addr, 1)
            if previous >= Int64(max_in_flight):
                _ = _counter_add(in_flight_addr, -1)
                continue
            var ctx = _TlsConnCtx(
                stream^,
                handler_addr,
                Int(Pointer[TlsAcceptor, _](to=acceptor)),
                peer,
                take_gil,
                handshake_timeout_ms,
                hello_budget_ms,
                io_timeout_ms,
                Int64(accepted_at_ms),
                in_flight_addr,
            )
            var ctx_ptr = unsafe_alloc[_TlsConnCtx](1)
            ctx_ptr.unsafe_write(ctx^)
            var arg = Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=Int(ctx_ptr.unsafe_bitcast[UInt8]())
            )
            try:
                _spawn_detached[_tls_trampoline[_tls_work[H]]](arg)
            except:
                ctx_ptr.unsafe_deinit_pointee()
                ctx_ptr.unsafe_free()
                _ = _counter_add(in_flight_addr, -1)
            continue
        # Bound the handshake first: this is the window a peer gets to
        # prove it speaks TLS. Without it a client that completes the TCP
        # handshake and then stays silent parks the entire loop here.
        _arm_fd_deadlines(fd, handshake_timeout_ms)
        # Same overall deadline as the concurrent path: one budget from
        # accept, first byte and SSL_accept drive sharing it.
        var serial_handshake_deadline = Int64(accepted_at_ms) + Int64(
            handshake_timeout_ms
        )
        # A TLS client speaks first. Make it prove that before committing
        # to a handshake: a silent peer is dropped here, with whatever is
        # left of the budget still unspent. The wait runs on its own
        # shorter budget (``_hello_budget``) — here it also decides how
        # long one silent peer can park the whole accept loop.
        var serial_hello_deadline = Int64(accepted_at_ms) + Int64(
            hello_budget_ms
        )
        var serial_remaining = _remaining_ms(
            serial_hello_deadline, hello_budget_ms
        )
        if serial_remaining < 0:
            continue
        if not _await_client_hello(fd, serial_remaining):
            continue
        var ssl_addr: Int
        try:
            ssl_addr = _handshake_until(
                acceptor, fd, serial_handshake_deadline, handshake_timeout_ms
            )
        except:
            # Handshake failure (bad client, no TLS, deadline expired):
            # drop the connection. ``stream`` is closed on drop.
            continue
        var tls = TlsStream(
            stream^, acceptor.ctx_addr(), ssl_addr, owns_ctx=False
        )
        # One overall deadline for request reads, response writes and the
        # keep-alive wait; every blocking operation draws on what is left.
        var serial_io_deadline = Int64(monotonic_ms()) + Int64(io_timeout_ms)
        # Dispatch by the negotiated ALPN protocol (RFC 7301).
        # ``""`` means no ALPN negotiated → fall back to HTTP/1.1.
        var proto = String("")
        try:
            proto = tls.alpn_selected()
        except:
            pass
        if proto == "h2":
            try:
                _serve_h2_connection(
                    handler_ptr[], tls, peer, serial_io_deadline, io_timeout_ms
                )
            except:
                # Protocol error / socket failure: close and move on.
                pass
        else:
            try:
                _serve_connection(
                    handler_ptr[],
                    tls,
                    date_cache,
                    peer,
                    serial_io_deadline,
                    io_timeout_ms,
                )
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
    io_deadline_ms: Int64 = 0,
    io_timeout_ms: Int = 0,
) raises:
    """Serve keep-alive requests on one TLS connection."""
    var read_buf = List[UInt8]()
    var write_buf = List[UInt8]()
    while True:
        read_buf.clear()
        try:
            _read_full_request(tls, read_buf, io_deadline_ms, io_timeout_ms)
        except:
            # EOF (client closed) or oversized request.
            return
        var req: Request
        try:
            req = _parse_http_request_bytes(Span[UInt8, _](read_buf), peer=peer)
        except:
            # Malformed request: 400 and close.
            try:
                var bad = build_error_response(400, "Bad Request")
                serialize_response_into(write_buf, date_cache, bad, False)
                _arm_remaining(tls.raw_fd(), io_deadline_ms, io_timeout_ms)
                _write_until(
                    tls,
                    Span[UInt8, _](write_buf),
                    io_deadline_ms,
                    io_timeout_ms,
                )
            except:
                pass
            return
        var keep_alive = _keep_alive(req.headers, req.version)
        var resp = _safe_serve(handler, req)
        serialize_response_into(write_buf, date_cache, resp, keep_alive)
        try:
            _arm_remaining(tls.raw_fd(), io_deadline_ms, io_timeout_ms)
            _write_until(
                tls, Span[UInt8, _](write_buf), io_deadline_ms, io_timeout_ms
            )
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
    io_deadline_ms: Int64 = 0,
    io_timeout_ms: Int = 0,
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
        _arm_remaining(tls.raw_fd(), io_deadline_ms, io_timeout_ms)
        var n = tls.read(tmp.unsafe_ptr(), _READ_CHUNK)
        if n <= 0:
            return  # EOF: peer closed the connection
        h2.feed(Span[UInt8, _](unsafe_ptr=tmp.unsafe_ptr(), length=n))
        _flush_h2(tls, h2, io_deadline_ms, io_timeout_ms)
        var ids = h2.take_completed_streams()
        for i in range(len(ids)):
            var sid = ids[i]
            var req = h2.take_request(sid)
            req.peer = peer
            var resp = _safe_serve(handler, req)
            if resp.body_stream:
                # Streaming body (SSE / NDJSON / background producer):
                # serve incrementally — begin → per-chunk DATA → end.
                _serve_h2_stream_response(
                    h2, tls, sid, resp^, tmp, io_deadline_ms, io_timeout_ms
                )
            else:
                h2.emit_response(sid, resp^)
        _flush_h2(tls, h2, io_deadline_ms, io_timeout_ms)
        if h2.goaway_received_flag():
            return  # peer asked us to stop; outbound already flushed


def _serve_h2_stream_response(
    mut h2: Http2Connection,
    mut tls: TlsStream,
    sid: Int,
    var resp: Response,
    mut tmp: List[UInt8],
    io_deadline_ms: Int64 = 0,
    io_timeout_ms: Int = 0,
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
    _flush_h2(tls, h2, io_deadline_ms, io_timeout_ms)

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
                    unsafe_ptr=chunk.unsafe_ptr().unsafe_offset(sent),
                    length=total - sent,
                ),
            )
            _flush_h2(tls, h2, io_deadline_ms, io_timeout_ms)
            if n <= 0:
                # Send window exhausted — read inbound frames
                # (WINDOW_UPDATE / GOAWAY) before sending more.
                if not _h2_pump(h2, tls, tmp, io_deadline_ms, io_timeout_ms):
                    return  # peer closed the connection
                if h2.goaway_received_flag():
                    return  # peer asked us to stop
                continue
            sent += n

    h2.end_stream_response(sid, trailers_k, trailers_v)
    _flush_h2(tls, h2, io_deadline_ms, io_timeout_ms)


def _h2_pump(
    mut h2: Http2Connection,
    mut tls: TlsStream,
    mut tmp: List[UInt8],
    io_deadline_ms: Int64 = 0,
    io_timeout_ms: Int = 0,
) raises -> Bool:
    """Read one chunk of TLS input into the h2 driver; False on EOF."""
    _arm_remaining(tls.raw_fd(), io_deadline_ms, io_timeout_ms)
    var n = tls.read(tmp.unsafe_ptr(), len(tmp))
    if n <= 0:
        return False
    h2.feed(Span[UInt8, _](unsafe_ptr=tmp.unsafe_ptr(), length=n))
    _flush_h2(tls, h2, io_deadline_ms, io_timeout_ms)
    return True


def _flush_h2(
    mut tls: TlsStream,
    mut h2: Http2Connection,
    io_deadline_ms: Int64 = 0,
    io_timeout_ms: Int = 0,
) raises:
    """Write every queued outbound byte of the H2 driver to the wire."""
    var out = h2.drain()
    if len(out) > 0:
        _arm_remaining(tls.raw_fd(), io_deadline_ms, io_timeout_ms)
        _write_until(tls, Span[UInt8, _](out), io_deadline_ms, io_timeout_ms)


# ── Request accumulation ────────────────────────────────────────────────────


def _read_full_request(
    mut tls: TlsStream,
    mut buf: List[UInt8],
    io_deadline_ms: Int64 = 0,
    io_timeout_ms: Int = 0,
) raises:
    """Read until one complete HTTP/1.1 request (headers + body) is
    buffered. Raises on EOF before a full request or on size caps."""
    var tmp = List[UInt8](capacity=_READ_CHUNK)
    tmp.resize(_READ_CHUNK, UInt8(0))
    while True:
        _arm_remaining(tls.raw_fd(), io_deadline_ms, io_timeout_ms)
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
    """Case-insensitive byte compare of ``pat`` against ``buf[start:start+n]``.
    """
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
    var out = String(capacity_bytes=s.byte_length())
    for b in s.as_bytes():
        var c = Int(b)
        if c >= 65 and c <= 90:
            out += chr(c + 32)
        else:
            out += chr(c)
    return out^
