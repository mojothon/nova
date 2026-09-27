"""Graceful shutdown support — drain in-flight requests on SIGTERM/SIGINT.

The flare reactor blocks the calling thread for the lifetime of the
connection, and a compiled Mojo binary's main thread never returns to
Python bytecode while it runs — so Python's signal handlers (which only
run on the main thread) would never fire for SIGTERM/SIGINT. The
master's ``SIGTERM -> wait 10s -> SIGKILL`` sequence therefore killed
workers immediately, dropping in-flight requests.

Why not ``pthread_sigmask`` + ``sigtimedwait`` (the first design)? The
Mojo runtime spawns 8 worker threads (``🔥 Thread0..7``) before
``main()`` runs, and they keep the *empty* default signal mask — the
blocking only covers the main thread and the watchdog. A process-wide
SIGTERM is delivered to the first thread that does not block it, so the
default terminate action fired anyway (exit 143).

This module therefore uses a **process-wide signal disposition** (the
one mechanism that applies to every thread, including runtime workers)
plus a fixed-address flag page:

- ``mmap`` a page at a compile-time address (``0x600000000000``, free
  user space on x86-64) with ``MAP_FIXED_NOREPLACE``; the flag cell
  lives at that address so the bare handler can reach it with no
  runtime context.
- install a minimal async-signal-safe handler for SIGTERM/SIGINT via
  ``signal()`` — it does one atomic store, nothing else (no malloc, no
  locks, no Python). Disposition is process-wide: whichever runtime
  thread receives the signal, the process survives.
- the watchdog pthread polls the flag every 200 ms; on set it calls
  flare's thread-safe ``HttpServer.drain(timeout_ms)`` (flare wakes the
  reactor via its wakeup fd; the reactor finishes in-flight requests,
  then exits the loop).
- the main thread runs ``HttpServer.serve`` exactly like the plain
  ``_serve`` path; when the reactor exits it sets a heap stop flag,
  joins the watchdog and frees the heap cells.

Why not a Python signal handler? A compiled binary's main thread never
returns to Python bytecode while the reactor runs, so the handler never
executes. And why not run ``serve`` on a pthread? A raw pthread has no
Python thread state — the first ``Python.dict()`` inside
``NovaRequest.__init__`` segfaults in ``PyDict_New`` (the reactor-on-
pthread first attempt). The watchdog never touches Python, so it is
safe by construction.

Usage from ``Nova.run``::

    app.run(host, port, reuse_port=True, graceful_shutdown_ms=10_000)

``graceful_shutdown_ms == 0`` (the default) keeps the previous
synchronous behavior unchanged.
"""

from std.atomic import Atomic, Ordering
from std.ffi import c_int, c_long, c_size_t, external_call
from std.memory import ArcPointer, Pointer, stack_allocation
from std.memory.alloc import unsafe_alloc

from flare.net import SocketAddr
from flare.tcp import TcpListener
from nova.http import HttpServer, ServerConfig

from nova.http.app_handler import SharedNovaHandler

comptime _OpaquePtr = Pointer[UInt8, MutUntrackedOrigin]

# glibc constants (x86-64 / linux-64).
comptime _SIGINT = c_int(2)
comptime _SIGTERM = c_int(15)
# Watchdog poll interval when no signal is pending (also bounds the
# post-serve join delay).
comptime _WATCH_TICK_US = 200_000

# ── signal flag page (fixed address) ──────────────────────────────────
# The bare async-signal-safe handler has no runtime context, so the flag
# cell lives at a compile-time address. 0x600000000000 is free user
# space on x86-64 and MAP_FIXED_NOREPLACE fails cleanly on a conflict.
comptime _FLAG_PAGE: Int = 0x600000000000
comptime _PAGE_BYTES: Int = 4096
comptime _PROT_RW: Int = 3  # PROT_READ | PROT_WRITE
comptime _MAP_PRIVATE: Int = 0x02
comptime _MAP_ANONYMOUS: Int = 0x20
comptime _MAP_FIXED_NOREPLACE: Int = 0x100000


# ── pthread / libc plumbing (FFI) ─────────────────────────────────────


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
            "nova.graceful: pthread_create failed rc=" + String(Int(rc))
        )
    return tid_ptr[unsafe_offset=0]


def _thread_join(tid: UInt64) raises:
    """Join a pthread; raise on failure."""
    var rc = external_call["pthread_join", c_int, UInt64, _OpaquePtr](
        tid, _null_ptr()
    )
    if Int(rc) != 0:
        raise Error(
            "nova.graceful: pthread_join failed rc=" + String(Int(rc))
        )


def _free_raw(ptr: _OpaquePtr):
    """Free a heap allocation that was created with ``unsafe_alloc``.

    Must use ``unsafe_free`` (the Mojo runtime allocator) — the glibc
    ``free()`` on an ``unsafe_alloc`` pointer aborts with
    ``free(): invalid pointer``.
    """
    var p = Pointer[UInt8, MutUntrackedOrigin](
        unsafe_from_address=Int(ptr)
    )
    p.unsafe_free()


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


# ── process-wide signal handler + fixed flag page ─────────────────────


def _sig_flag_store():
    """Store 1 into the fixed flag page (called from the handler)."""
    var a: Int = _FLAG_PAGE
    var p = Pointer[UInt8, MutUntrackedOrigin](
        unsafe_from_address=a
    ).unsafe_bitcast[Atomic[DType.uint8]]()
    p[].store[ordering=Ordering.RELEASE](UInt8(1))


def _sig_flag_load() -> Bool:
    """Load the fixed flag page (called from the watchdog poll)."""
    var a: Int = _FLAG_PAGE
    var p = Pointer[UInt8, MutUntrackedOrigin](
        unsafe_from_address=a
    ).unsafe_bitcast[Atomic[DType.uint8]]()
    return p[].load[ordering=Ordering.ACQUIRE]() != UInt8(0)


def _handler(sig: c_int):
    """Async-signal-safe handler: one atomic store, nothing else.

    Runs on whichever thread the kernel delivered the signal to —
    including the Mojo runtime workers, which never block signals. The
    process-wide disposition means the process survives and the flag
    flips instead of the default terminate action.
    """
    _sig_flag_store()


def _mmap_flag_page() raises:
    """Map the fixed flag page and zero the flag cell.

    ``MAP_FIXED_NOREPLACE`` makes a conflicting address a clean error
    instead of clobbering an existing mapping.

    Note: the ``external_call`` signature for ``mmap``/``munmap`` must
    match the one registered by flare's io_uring driver (same symbol
    name — a different signature fails at link time).
    """
    var addr: Int = _FLAG_PAGE
    var addr_ptr = _OpaquePtr(unsafe_from_address=addr)
    var rc = external_call["mmap", Pointer[UInt8, MutUntrackedOrigin]](
        addr_ptr,
        c_size_t(_PAGE_BYTES),
        c_int(_PROT_RW),
        c_int(_MAP_PRIVATE | _MAP_ANONYMOUS | _MAP_FIXED_NOREPLACE),
        c_int(-1),
        c_long(0),
    )
    if Int(rc) == -1:
        raise Error(
            "nova.graceful: mmap flag page at 0x600000000000 failed"
        )
    var p = Pointer[UInt8, MutUntrackedOrigin](
        unsafe_from_address=addr
    ).unsafe_bitcast[Atomic[DType.uint8]]()
    p[].store[ordering=Ordering.RELEASE](UInt8(0))


def _munmap_flag_page():
    """Release the fixed flag page (process is about to exit anyway)."""
    var addr: Int = _FLAG_PAGE
    var addr_ptr = _OpaquePtr(unsafe_from_address=addr)
    _ = external_call["munmap", c_int](addr_ptr, c_size_t(_PAGE_BYTES))


def _install_handlers() raises:
    """Install the process-wide SIGTERM/SIGINT handler.

    Disposition is process-wide: every thread — including the Mojo
    runtime workers with an empty signal mask — uses this handler, so a
    process-wide signal flips the flag instead of terminating.
    """
    var r1 = external_call["signal", _OpaquePtr, c_int, def(c_int) thin](
        _SIGTERM, _handler
    )
    if Int(r1) == -1:
        raise Error("nova.graceful: signal(SIGTERM) failed")
    var r2 = external_call["signal", _OpaquePtr, c_int, def(c_int) thin](
        _SIGINT, _handler
    )
    if Int(r2) == -1:
        raise Error("nova.graceful: signal(SIGINT) failed")


# ── Watchdog context ──────────────────────────────────────────────────


struct _WatchCtx(Movable):
    """Heap-allocated context shared with the signal watchdog pthread.

    The watchdog copies ``srv`` (ArcPointer — refcounted) so the server
    outlives the main-thread handle until join, reads the stop-flag
    address, and calls ``drain`` through its own handle. The heap slot
    lives until ``pthread_join`` returns.
    """

    var srv: ArcPointer[HttpServer]
    """Server handle shared with the main thread (for drain)."""

    var timeout_ms: Int
    """Drain budget passed to ``HttpServer.drain``."""

    var stop_addr: Int
    """Heap address of the stop flag (an ``Atomic[uint8]`` cell)."""

    def __init__(
        out self,
        srv: ArcPointer[HttpServer],
        timeout_ms: Int,
        stop_addr: Int,
    ):
        self.srv = srv
        self.timeout_ms = timeout_ms
        self.stop_addr = stop_addr


def _watch_entry(arg: _OpaquePtr) -> _OpaquePtr:
    """Watchdog-thread body: poll the signal flag, then drain.

    Pure libc work — never touches Python, so a raw pthread is safe.
    If the reactor exits without a signal (serve returned for another
    reason), the main thread flips the stop flag and the loop exits
    within one tick. Never raises across the pthread boundary.
    """
    var ctx_addr = Int(arg)
    var ctx_ptr = Pointer[UInt8, MutUntrackedOrigin](
        unsafe_from_address=ctx_addr
    ).unsafe_bitcast[_WatchCtx]()
    while True:
        if _sig_flag_load():
            print(
                "Nova: graceful shutdown requested — draining in-flight"
                " requests (up to " + String(ctx_ptr[].timeout_ms) + " ms)..."
            )
            try:
                _ = ctx_ptr[].srv[].drain(ctx_ptr[].timeout_ms)
            except e:
                print("Nova: graceful watchdog drain error: " + String(e))
            break
        if _flag_load(ctx_ptr[].stop_addr):
            break
        _ = external_call["usleep", c_int, c_int](c_int(_WATCH_TICK_US))
    return _null_ptr()


# ── Public serve path ─────────────────────────────────────────────────


def serve_graceful(
    var handler: SharedNovaHandler,
    host: String,
    port: Int,
    reuse_port: Bool,
    timeout_ms: Int,
) raises:
    """Serve with in-flight draining on SIGTERM/SIGINT.

    Runs the flare reactor on the main thread (identical to the plain
    ``_serve`` path) while a watchdog pthread waits for SIGTERM/SIGINT
    and calls ``HttpServer.drain(timeout_ms)``. *timeout_ms* must be
    positive.
    """
    if timeout_ms <= 0:
        raise Error(
            "nova.graceful.serve_graceful: timeout_ms must be > 0, got "
            + String(timeout_ms)
        )

    var addr_str = host + ":" + String(port)
    var addr = SocketAddr.parse(addr_str)

    var listener = TcpListener.bind_with_options(addr, reuse_port=reuse_port)
    # Same tuning as the plain _serve path (see app.mojo): keep-alive
    # effectively unbounded, long idle/write windows for blocking handlers.
    var config = ServerConfig(
        max_keepalive_requests=1_000_000,
        idle_timeout_ms=120_000,
        write_timeout_ms=120_000,
        # Body-wait deadline; same reasoning as app.mojo — see the note
        # there. Kept identical on both serve paths deliberately: a stalled
        # upload behaves the same whichever entry point started the server.
        read_body_timeout_ms=30_000,
    )
    var server = HttpServer(listener^, config^)
    var srv = ArcPointer[HttpServer](server^)

    # ── stop flag (heap Atomic[uint8]) ──
    var stop_ptr = unsafe_alloc[UInt8](1)
    stop_ptr.unsafe_write(copy=(UInt8(0)))
    var stop_addr = Int(stop_ptr)

    # ── fixed signal flag page + process-wide handlers ──
    _mmap_flag_page()
    try:
        _install_handlers()
    except e:
        _free_raw(stop_ptr.unsafe_bitcast[UInt8]())
        raise e^

    # Allocate the shared heap slot, spawn the watchdog pthread.
    var ctx_slot = unsafe_alloc[_WatchCtx](1)
    ctx_slot.unsafe_write(
        _WatchCtx(srv.copy(), timeout_ms, stop_addr)
    )
    var tid: UInt64
    try:
        tid = _thread_spawn(_watch_entry, ctx_slot.unsafe_bitcast[UInt8]())
    except e:
        ctx_slot.unsafe_deinit_pointee()
        _free_raw(ctx_slot.unsafe_bitcast[UInt8]())
        _free_raw(stop_ptr.unsafe_bitcast[UInt8]())
        _munmap_flag_page()
        raise e^

    print("Nova Framework is running!")
    print("Listening on http://" + addr_str)
    print(
        "Graceful shutdown: drain in-flight requests up to "
        + String(timeout_ms)
        + " ms on SIGTERM/SIGINT"
    )
    if reuse_port:
        print("SO_REUSEPORT enabled — ready for multi-process scaling.")
    print("Powered by Nova Team.")

    # Run the reactor on the main thread — the proven synchronous path
    # (handlers touch Python; a raw pthread would segfault on the first
    # Python call).
    var serve_ok = True
    try:
        srv[].serve(handler^)
    except e:
        print("Nova: graceful serve exited with error: " + String(e))
        serve_ok = False

    print("Nova: serve loop exited — in-flight requests drained.")
    _flag_store(stop_addr, True)
    _thread_join(tid)

    # Reclaim the heap cells now that the watchdog has been joined.
    var ctx_ptr = ctx_slot.unsafe_bitcast[UInt8]()
    ctx_slot.unsafe_deinit_pointee()
    _free_raw(ctx_ptr)
    _free_raw(stop_ptr.unsafe_bitcast[UInt8]())
    _munmap_flag_page()

    if not serve_ok:
        raise Error("Nova: graceful serve exited with error (see above)")
