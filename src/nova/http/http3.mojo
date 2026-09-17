"""Nova HTTP/3 (QUIC) server — background-thread QUIC reactor.

Runs Flare's ``QuicListener`` on a dedicated pthread, dispatching H3
requests to a shared :class:`NovaAppHandler` via ``ArcPointer``, while
the main thread continues to serve HTTP/1.1 over TCP.  Both transports
share one handler instance, so routes, middleware, hooks and exception
handlers behave identically regardless of how the client connects.

The reactor loop mirrors flare's ``serve_http3`` (tick → dispatch
completed H3 streams → drain egress → advance timers) but is owned by
nova: the stop flag is a plain heap ``Atomic`` cell instead of a private
listener field, and the loop runs in the background instead of blocking
the main thread.

Usage (via :meth:`Nova.run`)::

    app.run("0.0.0.0", 8443, ssl_certfile="cert.pem",
            ssl_keyfile="key.pem", http3=True)

Thread safety:
- The stop flag is a heap ``Atomic[uint8]`` cell (release-store /
  acquire-load), the same pattern as flare's scheduler and nostos's
  flusher.
- The handler is shared through an ``ArcPointer[NovaAppHandler]``; the
  thread keeps its own copy so the handler outlives the main-thread
  handle until the pthread has been joined.
- The thread body never raises across the pthread boundary: every
  raising call is wrapped in try/except, matching flare's worker-entry
  contract.
- The thread has no Python thread state, so requests that may reach
  CPython are served inside ``PyGILState_Ensure`` /
  ``PyGILState_Release``.  Requests Nova can prove Python-free (see
  ``NovaAppHandler.python_free``) are served without touching the GIL
  at all.
"""

from std.atomic import Atomic, Ordering
from std.collections import List, Optional
from std.ffi import c_int, external_call
from std.memory import ArcPointer, Pointer, stack_allocation
from std.memory.alloc import unsafe_alloc

from flare.quic import QuicListener, QuicServerConfig
from flare.tls.rustls_quic import RustlsQuicConfig

from nova.core.clock import monotonic_ms
from nova.http.app_handler import NovaAppHandler

comptime _OpaquePtr = Pointer[UInt8, MutUntrackedOrigin]


# ── pthread plumbing (FFI) ────────────────────────────────────────────


def _null_ptr() -> _OpaquePtr:
    """Return a null ``_OpaquePtr`` (Mojo forbids the 0 literal)."""
    var z = 0
    return _OpaquePtr(unsafe_from_address=z)


def _thread_spawn(
    entry: def(_OpaquePtr) thin -> _OpaquePtr, arg: _OpaquePtr
) raises -> UInt64:
    """Create a pthread running ``entry(arg)``; return its tid."""
    var tid_stack = stack_allocation[1, UInt64]()
    var tid_ptr = Pointer[UInt64, MutUntrackedOrigin](
        unsafe_from_address=Int(tid_stack)
    )
    var rc = external_call[
        "pthread_create",
        c_int,
        Pointer[UInt64, MutUntrackedOrigin],
        _OpaquePtr,
        def(_OpaquePtr) thin -> _OpaquePtr,
        _OpaquePtr,
    ](tid_ptr, _null_ptr(), entry, arg)
    if Int(rc) != 0:
        raise Error(
            "nova.http.http3: pthread_create failed rc=" + String(Int(rc))
        )
    return tid_ptr[unsafe_offset=0]


def _thread_join(tid: UInt64) raises:
    """Join a pthread; raise on failure."""
    var rc = external_call["pthread_join", c_int, UInt64, _OpaquePtr](
        tid, _null_ptr()
    )
    if Int(rc) != 0:
        raise Error(
            "nova.http.http3: pthread_join failed rc=" + String(Int(rc))
        )


def _flag_store(addr: Int, value: Bool):
    """Release-store a stop flag into the heap Atomic cell at *addr*."""
    var p = Pointer[UInt8, MutUntrackedOrigin](
        unsafe_from_address=addr
    ).unsafe_bitcast[Atomic[DType.uint8]]()
    p[].store[ordering=Ordering.RELEASE](UInt8(1) if value else UInt8(0))


def _flag_load(addr: Int) -> Bool:
    """Acquire-load the stop flag from the heap Atomic cell at *addr*."""
    var p = Pointer[UInt8, MutUntrackedOrigin](
        unsafe_from_address=addr
    ).unsafe_bitcast[Atomic[DType.uint8]]()
    return p[].load[ordering=Ordering.ACQUIRE]() != UInt8(0)


def _free_raw(ptr: _OpaquePtr):
    """Free a heap allocation that was created with ``unsafe_alloc``.

    Must use ``unsafe_free`` (the Mojo runtime allocator) — the glibc
    ``free()`` on an ``unsafe_alloc`` pointer aborts with
    ``free(): invalid pointer``.
    """
    var freed_ptr = Pointer[UInt8, MutUntrackedOrigin](
        unsafe_from_address=Int(ptr)
    )
    freed_ptr.unsafe_free()


# ── GIL plumbing (linked libpython) ────────────────────────────────────
#
# A raw pthread has no Python thread state, and touching CPython from
# one is a *segfault* rather than an exception: historically the first
# victim was the ``Python.dict()`` in ``NovaRequest.__init__``, which
# died in ``PyDict_New`` at CPython 3.14's ``_Py_freelists_GET``
# (per-thread freelists read from an uninitialised thread state).  So
# request handling must be inside ``PyGILState_Ensure`` — callable from
# any native thread, and it bootstraps the thread state on first use.
#
# What changed since: there is no longer a *mandatory* Python call per
# request (the DI slots are materialised lazily), so the GIL is now
# taken only for requests Nova cannot prove Python-free — see
# ``NovaAppHandler.python_free``.  The symbol is still referenced, so
# the binary must keep linking libpython, same pattern as
# ``nova.orm.SQLiteFFIDriver``'s ``-Xlinker -lsqlite3``:
#
#     mojo build -Xlinker -L<env>/lib -Xlinker -lpython3.14
#
# (``mojo run``/JIT cannot resolve the external symbol, matching the
# documented sqlite-ffi behaviour.)


def _gil_enter() -> c_int:
    """Call ``PyGILState_Ensure()``; returns the GIL state token."""
    return external_call["PyGILState_Ensure", c_int]()


def _gil_leave(state: c_int):
    """Call ``PyGILState_Release(state)``."""
    _ = external_call["PyGILState_Release", c_int](state)


# ── TLS material loading ──────────────────────────────────────────────


def _read_pem(path: String) raises -> String:
    """Read a PEM file as text via the builtin ``open``."""
    var content: String
    with open(path, "r") as f:
        content = f.read()
    return content^


# ── Shared thread context ─────────────────────────────────────────────


struct H3Ctx(Movable):
    """Heap-allocated context shared with the h3 pthread.

    Lives until the thread is joined: the pthread reads these fields
    directly from the heap slot, and the main thread frees the slot
    only after ``pthread_join`` has returned.  ``listener`` is kept in
    an ``Optional`` so the thread can take ownership of the reactor
    (move it out of the shared slot into a thread-local), which keeps
    the loop's mutable access unambiguous.
    """

    var arc: ArcPointer[NovaAppHandler]
    """Shared handler reference; the thread copies it so the handler
    outlives the main-thread handle until join."""

    var listener: Optional[QuicListener]
    """The QUIC reactor; taken by the thread on entry."""

    var stop_addr: Int
    """Heap address of the stop flag (an ``Atomic[bool]`` cell)."""

    def __init__(
        out self,
        arc: ArcPointer[NovaAppHandler],
        var listener: QuicListener,
        stop_addr: Int,
    ):
        self.arc = arc
        self.listener = Optional(listener^)
        self.stop_addr = stop_addr


def _h3_entry(arg: _OpaquePtr) -> _OpaquePtr:
    """HTTP/3 reactor-thread body: tick → dispatch → egress → timers.

    Never raises across the pthread boundary; every raising call is
    swallowed and the loop continues until the stop flag is set.
    """
    var ctx_addr = Int(arg)
    var ctx_ptr = Pointer[UInt8, MutUntrackedOrigin](
        unsafe_from_address=ctx_addr
    ).unsafe_bitcast[H3Ctx]()
    var arc = ctx_ptr[].arc.copy()
    var listener = ctx_ptr[].listener.take()
    while not _flag_load(ctx_ptr[].stop_addr):
        try:
            _ = listener.tick(timeout_ms=100)
        except:
            pass
        try:
            var slots = listener.connection_count()
            for slot in range(slots):
                var ready = listener.take_http3_completed_streams(slot)
                for j in range(len(ready)):
                    var stream_id = ready[j]
                    var req = listener.take_http3_request(slot, stream_id)
                    # This raw pthread has no Python thread state, so
                    # anything that reaches CPython must run holding the
                    # GIL.  Requests Nova can prove pure Mojo (raw routes,
                    # or an app with nothing but raw routes) skip the
                    # handshake instead of paying Ensure/Release for
                    # nothing — and skipping it also keeps a Python-free
                    # H3 lane off the main thread's GIL entirely.
                    var gil_state: Optional[c_int] = Optional[c_int]()
                    if not arc[].python_free(
                        String(req.method), String(req.url)
                    ):
                        gil_state = Optional(_gil_enter())
                    try:
                        var resp = arc[].serve(req^)
                        _ = listener.emit_http3_response(
                            slot, stream_id, resp^
                        )
                    except:
                        pass
                    if gil_state:
                        _gil_leave(gil_state.value())
        except:
            pass
        try:
            _ = listener.drain_all_egress()
        except:
            pass
        try:
            _ = listener.advance_timers(monotonic_ms())
        except:
            pass
    listener.shutdown()
    return _null_ptr()


# ── Public handle ─────────────────────────────────────────────────────


struct H3Server:
    """Owns one background HTTP/3 pthread (bind → spawn → stop → join).

    The zero value (``H3Server()``) is a valid no-thread sentinel:
    ``stop_and_join`` is a no-op while ``_tid == 0``.
    """

    var _tid: UInt64
    """pthread id, or 0 while no thread is running."""

    var _ctx_addr: Int
    """Heap address of the :class:`H3Ctx` (0 while no thread)."""

    var _stop_addr: Int
    """Heap address of the stop flag cell (0 while no thread)."""

    var _local_port: Int
    """Resolved UDP port (useful when the requested port was 0)."""

    def __init__(out self):
        self._tid = UInt64(0)
        self._ctx_addr = 0
        self._stop_addr = 0
        self._local_port = 0

    @staticmethod
    def bind(
        host: String,
        port: Int,
        cert_file: String,
        key_file: String,
        arc: ArcPointer[NovaAppHandler],
    ) raises -> H3Server:
        """Load TLS material, bind the QUIC listener, spawn the pthread.

        On failure every heap cell is freed before the error propagates.
        """
        var tls = RustlsQuicConfig()
        tls.cert_chain_pem = _read_pem(cert_file)
        tls.private_key_pem = _read_pem(key_file)
        tls.alpn_protocols = ["h3"]
        var cfg = QuicServerConfig()
        cfg.host = host
        cfg.port = UInt16(port)
        cfg.rustls_config = tls^
        var listener = QuicListener.bind(cfg^)
        var bound_port = Int(listener.local_addr().port)

        var stop_ptr = unsafe_alloc[UInt8](1)
        stop_ptr.unsafe_write(copy=(UInt8(0)))
        var stop_addr = Int(stop_ptr)

        var ctx_ptr = unsafe_alloc[H3Ctx](1)
        ctx_ptr.unsafe_write(H3Ctx(arc.copy(), listener^, stop_addr))

        var tid: UInt64
        try:
            tid = _thread_spawn(_h3_entry, ctx_ptr.unsafe_bitcast[UInt8]())
        except e:
            ctx_ptr.unsafe_deinit_pointee()
            _free_raw(ctx_ptr.unsafe_bitcast[UInt8]())
            _free_raw(stop_ptr.unsafe_bitcast[UInt8]())
            raise e^

        var out = H3Server()
        out._tid = tid
        out._ctx_addr = Int(ctx_ptr)
        out._stop_addr = stop_addr
        out._local_port = bound_port
        return out^

    def local_port(self) -> Int:
        """Return the resolved UDP port (useful when *port* was 0)."""
        return self._local_port

    def stop_and_join(mut self) raises:
        """Set the stop flag, join the pthread, then free ctx + flag cells.

        Idempotent: after a successful join the handle is zeroed so a
        second call is a no-op.
        """
        if self._tid == 0:
            return
        _flag_store(self._stop_addr, True)
        _thread_join(self._tid)
        var ctx_ptr = Pointer[UInt8, MutUntrackedOrigin](
            unsafe_from_address=self._ctx_addr
        ).unsafe_bitcast[H3Ctx]()
        ctx_ptr.unsafe_deinit_pointee()
        _free_raw(ctx_ptr.unsafe_bitcast[UInt8]())
        _free_raw(
            Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=self._stop_addr
            )
        )
        self._tid = UInt64(0)
        self._ctx_addr = 0
        self._stop_addr = 0
        self._local_port = 0
