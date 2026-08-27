"""Cross-worker event fan-out bus for Nova.

``nova.events.EventBus`` is an *in-process* bus: with Nova's
multi-worker mode (``nova run --workers N``) each worker is its own
process, so an event emitted in one worker never reaches handlers
registered in the others.  ``CrossProcessBus`` closes that gap with a
UDP *multicast* channel on loopback:

- Every worker constructs a ``CrossProcessBus`` on the same port and
  joins the same multicast group; ``publish()`` fans the event out to
  *all* workers (multicast, not unicast, so no single-receiver
  arbitration like plain UDP + ``SO_REUSEADDR``).
- A background receive thread delivers inbound events to the local
  handler table with the same glob semantics as ``EventBus``
  (``"user.*"`` matches ``"user.created"``).
- The bus is lossy by design (UDP): it is a fan-out *signal* channel
  (WS room membership, SSE tick, cache invalidation), not a durable
  queue.  Use it for at-most-once broadcasts.

Typical wiring::

    # In every worker, at startup:
    var bus = CrossProcessBus(port=47357)
    bus.on("order.*", handle_order_event)   # Python callable, same as EventBus
    bus.start()

    # In a handler on any worker:
    bus.publish("order.created", order_data)  # delivered to all workers

Handlers registered via :meth:`on` are Python callables invoked as
``handler(topic, payload)`` — identical to ``EventBus.on``, so the
same callback can be shared between the in-process bus and the
cross-process bus.

Lifecycle: ``start()`` spawns the receive thread (idempotent);
``stop()`` clears the loop and joins it; the deinitializer best-effort
stops the thread.  The socket is bound to ``0.0.0.0`` on ``port`` with
``SO_REUSEADDR`` so multiple workers may share the port.
"""

from std.collections import List
from std.python import Python, PythonObject


# ── Python dict helpers ───────────────────────────────────────────────────


def _py_dict_get(d: PythonObject, key: String) raises -> PythonObject:
    """Get value from Python dict, returning None if missing."""
    var _get = Python.evaluate("lambda d, k: d.get(k)")
    return _get(d, PythonObject(key))


def _py_list_len(lst: PythonObject) raises -> Int:
    var _len = Python.evaluate("lambda x: len(x)")
    return Int(py=_len(lst))


# ── Cross-process bus ─────────────────────────────────────────────────────


struct CrossProcessBus(Movable):
    """UDP-multicast fan-out bus bridging the in-process EventBus
    across Nova workers (see module docstring for semantics).
    """

    var _callbacks: PythonObject  # Python dict[event_pat -> list[callable]]
    var _lock: PythonObject       # threading.Lock
    var _send_sock: PythonObject  # UDP sender (multicast egress)
    var _recv_sock: PythonObject  # UDP receiver (multicast ingress)
    var _thread: PythonObject     # background receive thread (None until start)
    var _running: PythonObject    # threading.Event
    var _recv_fn: PythonObject    # injected receive-loop callable
    var _send_fn: PythonObject    # injected send callable
    var _group: String            # multicast group address
    var _port: Int                # multicast port

    def __init__(
        out self,
        port: Int = 47357,
        group: String = "224.0.0.251",
    ) raises:
        """Create a cross-process bus.

        Args:
            port: Multicast port shared by all workers.  Workers must
                use the same port to form one broadcast domain.
            group: Multicast group address (defaults to the admin
                scoped ``224.0.0.251``, link-local and loopback-safe).
        """
        var _socket = Python.import_module("socket")
        var _threading = Python.import_module("threading")
        var _struct = Python.import_module("struct")

        # Inject the Python receive/send functions into a fresh namespace.
        # (Sources are local strings: Mojo has no module-level globals.)
        var ns = Python.evaluate("lambda: dict()")()
        var _exec = Python.evaluate("lambda c, n: exec(c, n)")

        # Receive loop: drain UDP datagrams, JSON-decode, glob-match the
        # topic against registered patterns, invoke handlers outside the
        # lock, swallow per-handler exceptions, loop on socket.timeout,
        # and exit when `running` clears.
        var recv_src = """def _nova_bus_recv_loop(sock, callbacks, lock, running, timeout):
    import json, fnmatch, socket as _sock
    sock.settimeout(timeout)
    while running.is_set():
        try:
            data, _addr = sock.recvfrom(65536)
            msg = json.loads(data.decode('utf-8'))
            topic = msg['t']
            payload = msg['p']
            with lock:
                pats = [p for p in list(callbacks.keys()) if fnmatch.fnmatch(topic, p)]
                snap = [(p, list(callbacks[p])) for p in pats]
            for _pat, hdls in snap:
                for h in hdls:
                    try:
                        h(topic, payload)
                    except Exception:
                        pass
        except _sock.timeout:
            continue
        except Exception:
            break
"""
        _ = _exec(PythonObject(recv_src), ns)

        var send_src = """def _nova_bus_send(sock, group, port, topic, payload):
    import json
    data = json.dumps({'t': topic, 'p': payload}).encode('utf-8')
    sock.sendto(data, (group, port))
"""
        _ = _exec(PythonObject(send_src), ns)

        var _get = Python.evaluate("lambda d, k: d[k]")
        self._recv_fn = _get(ns, PythonObject("_nova_bus_recv_loop"))
        self._send_fn = _get(ns, PythonObject("_nova_bus_send"))

        self._callbacks = Python.evaluate("lambda: {}")()
        self._lock = _threading.Lock()
        self._running = _threading.Event()

        # Sender socket: multicast egress over loopback, loop enabled so
        # the publishing worker also receives its own datagram (giving
        # uniform "all workers including me" semantics).
        self._send_sock = _socket.socket(
            _socket.AF_INET, _socket.SOCK_DGRAM, _socket.IPPROTO_UDP,
        )
        _ = self._send_sock.setsockopt(
            _socket.IPPROTO_IP,
            _socket.IP_MULTICAST_IF,
            _socket.inet_aton("127.0.0.1"),
        )
        _ = self._send_sock.setsockopt(
            _socket.IPPROTO_IP, _socket.IP_MULTICAST_LOOP, 1,
        )

        # Receiver socket: shared port + membership in the group.
        self._recv_sock = _socket.socket(
            _socket.AF_INET, _socket.SOCK_DGRAM, _socket.IPPROTO_UDP,
        )
        _ = self._recv_sock.setsockopt(_socket.SOL_SOCKET, _socket.SO_REUSEADDR, 1)
        var _mk_tuple = Python.evaluate("lambda a, b: (a, b)")
        var bind_args = _mk_tuple(PythonObject(""), PythonObject(port))
        _ = self._recv_sock.bind(bind_args)
        var mreq = _struct.pack(
            "4s4s",
            _socket.inet_aton(group),
            _socket.inet_aton("127.0.0.1"),
        )
        _ = self._recv_sock.setsockopt(
            _socket.IPPROTO_IP, _socket.IP_ADD_MEMBERSHIP, mreq,
        )

        self._thread = Python.evaluate("lambda: None")()
        self._group = group
        self._port = port

    # ── Subscription API (mirrors EventBus) ─────────────────────────

    def on(mut self, event_pat: String, handler: PythonObject) raises:
        """Register *handler* for *event_pat* (glob ``*`` wildcard).

        *handler* is a Python callable invoked as
        ``handler(topic, payload)`` when a datagram whose topic matches
        *event_pat* arrives — from any worker, including this one.
        """
        var _acquire = Python.evaluate("lambda lk: lk.acquire()")
        var _release = Python.evaluate("lambda lk: lk.release()")
        _ = _acquire(self._lock)

        var existing = _py_dict_get(self._callbacks, event_pat)
        var is_none = Int(
            py=Python.evaluate("lambda o: int(o is None)")(existing),
        )

        var _setitem = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")
        if is_none == 1:
            var new_list = Python.list()
            _ = new_list.append(handler)
            _ = _setitem(
                self._callbacks, PythonObject(event_pat), new_list,
            )
        else:
            _ = existing.append(handler)
            _ = _setitem(
                self._callbacks, PythonObject(event_pat), existing,
            )

        _ = _release(self._lock)

    def off(mut self, event_pat: String, handler: PythonObject) raises:
        """Remove a previously registered handler (no-op if absent)."""
        var _acquire = Python.evaluate("lambda lk: lk.acquire()")
        var _release = Python.evaluate("lambda lk: lk.release()")
        _ = _acquire(self._lock)

        var existing = _py_dict_get(self._callbacks, event_pat)
        var is_none = Int(
            py=Python.evaluate("lambda o: int(o is None)")(existing),
        )
        if is_none == 1:
            _ = _release(self._lock)
            return

        var remaining = Python.list()
        var n = _py_list_len(existing)
        var _is_same = Python.evaluate("lambda a, b: int(a is b)")
        for i in range(n):
            var h = existing[PythonObject(i)]
            if Int(py=_is_same(h, handler)) == 0:
                _ = remaining.append(h)

        var _setitem = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")
        if _py_list_len(remaining) == 0:
            var _pop = Python.evaluate("lambda d, k: d.pop(k, None)")
            _ = _pop(self._callbacks, PythonObject(event_pat))
        else:
            _ = _setitem(
                self._callbacks, PythonObject(event_pat), remaining,
            )

        _ = _release(self._lock)

    # ── Publishing ─────────────────────────────────────────────────

    def publish(mut self, topic: String, payload: PythonObject) raises:
        """Fan *topic* + *payload* out to every worker on the group.

        The payload is JSON-serialised (Python ``json``), so it should
        be JSON-serialisable: dict / list / str / int / float / bool /
        None.  Delivery is at-most-once; callers must tolerate loss.
        """
        _ = self._send_fn(
            self._send_sock,
            PythonObject(self._group),
            PythonObject(self._port),
            PythonObject(topic),
            payload,
        )

    # ── Lifecycle ──────────────────────────────────────────────────

    def start(mut self) raises:
        """Start the background receive thread (idempotent)."""
        if self.is_running():
            return
        _ = self._running.set()
        var _spawn = Python.evaluate(
            "lambda f, s, c, l, r, t: "
            "__import__('threading').Thread("
            "target=f, args=(s, c, l, r, t), daemon=True)"
        )
        self._thread = _spawn(
            self._recv_fn,
            self._recv_sock,
            self._callbacks,
            self._lock,
            self._running,
            PythonObject(0.5),
        )
        _ = self._thread.start()

    def stop(mut self) raises:
        """Stop the receive thread and join it (idempotent)."""
        if not self.is_running():
            return
        _ = self._running.clear()
        var is_none = Int(
            py=Python.evaluate("lambda o: int(o is None)")(self._thread),
        )
        if is_none == 0:
            var _join = Python.evaluate("lambda t: t.join(2.0)")
            _ = _join(self._thread)
            self._thread = Python.evaluate("lambda: None")()

    def is_running(self) raises -> Bool:
        """True while the receive thread is active."""
        var _is_set = Python.evaluate("lambda e: int(e.is_set())")
        return Int(py=_is_set(self._running)) == 1

    def handler_count(self) raises -> Int:
        """Total number of registered handlers."""
        var total: Int = 0
        var _values = Python.evaluate("lambda d: list(d.values())")
        var py_vals = _values(self._callbacks)
        var n_vals = _py_list_len(py_vals)
        for i in range(n_vals):
            var handlers = py_vals[PythonObject(i)]
            total += _py_list_len(handlers)
        return total

    def port(self) -> Int:
        """The multicast port this bus publishes to."""
        return self._port

    # ── Teardown ───────────────────────────────────────────────────

    def __deinit__(deinit self):
        """Best-effort stop of the receive thread (no exceptions)."""
        try:
            var _is_set = Python.evaluate("lambda e: int(e.is_set())")
            if Int(py=_is_set(self._running)) == 1:
                _ = self._running.clear()
        except:
            pass
