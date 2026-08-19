"""WebSocket room-based broadcasting for Nova.

``WsRoom`` provides lightweight room management for Flare's
``WsConnection``. Because ``WsConnection`` is ``Movable`` (not ``Copyable``)
and cannot be wrapped in ``PythonObject`` (Mojo 1.0b2 limitation), room
membership is tracked by **peer address identity** (``ip:port`` string).
Messages are relayed cooperatively: each handler must call ``drain()``
periodically to deliver queued broadcasts to its own connection.

Under the hood, member lists and message queues live in Python dicts
on ``sys._nova_ws_rooms`` and ``sys._nova_ws_queues``.

Usage::

    from nova.ws.room import WsRoom
    from nova.ws import WsConnection, WsOpcode

    def chat_handler(mut conn: WsConnection) raises:
        var room = WsRoom("lobby")
        room.join(conn)
        while True:
            var frame = conn.recv()
            if frame.opcode == WsOpcode.CLOSE:
                room.leave(conn)
                break
            room.broadcast(frame.text_payload())
            room.drain(conn)   # deliver queued messages

Limitations:
* Messages are delivered only after ``drain()`` is called, which happens
  after each ``recv()`` returns.  A silent peer will not receive
  broadcasts until it sends a frame of its own (blocking-read
  constraint).  For real-time fan-out without this limitation, use an
  external pub/sub (Redis, NATS).
* Room state is per-process (not distributed).
* Dead connections are NOT automatically pruned — broadcasts are
  best-effort and ``send_text`` errors are silently ignored.
* ``broadcast_to_room`` is a convenience that cannot call ``drain()``
  (it has no connection reference).
"""

from std.python import Python, PythonObject
from std.collections import List

from flare.net import SocketAddr
from nova.ws import WsConnection, WsCloseCode


# ── Python-side global storage helpers ─────────────────────────────────────────


def _rooms_dict() raises -> PythonObject:
    """Return (or create) the global rooms dict on ``sys``."""
    var py_fn = Python.evaluate(
        "lambda: __import__('sys').__dict__.setdefault("
        "    '_nova_ws_rooms', dict())"
    )
    return py_fn()


def _queues_dict() raises -> PythonObject:
    """Return (or create) the global message-queue dict on ``sys``."""
    var py_fn = Python.evaluate(
        "lambda: __import__('sys').__dict__.setdefault("
        "    '_nova_ws_queues', dict())"
    )
    return py_fn()


def _room_members(room_id: String) raises -> PythonObject:
    """Return (or create) the member list for *room_id*."""
    var rooms = _rooms_dict()
    var py_has = Python.evaluate("lambda d, k: k in d")
    if Int(py=Python.int(py_has(rooms, PythonObject(room_id)))) == 0:
        var py_setitem = Python.evaluate(
            "lambda d, k, v: d.__setitem__(k, v)"
        )
        _ = py_setitem(rooms, PythonObject(room_id), Python.evaluate("lambda: []")())
    var py_get = Python.evaluate("lambda d, k: d[k]")
    return py_get(rooms, PythonObject(room_id))


def _room_queue(room_id: String) raises -> PythonObject:
    """Return (or create) the message queue list for *room_id*."""
    var queues = _queues_dict()
    var py_has = Python.evaluate("lambda d, k: k in d")
    if Int(py=Python.int(py_has(queues, PythonObject(room_id)))) == 0:
        var py_setitem = Python.evaluate(
            "lambda d, k, v: d.__setitem__(k, v)"
        )
        _ = py_setitem(queues, PythonObject(room_id), Python.evaluate("lambda: []")())
    var py_get = Python.evaluate("lambda d, k: d[k]")
    return py_get(queues, PythonObject(room_id))


def _peer_key(addr: SocketAddr) -> String:
    """Convert a SocketAddr to a room-member identity string."""
    return String(addr.ip) + ":" + String(Int(addr.port))


def _pop_peer_messages(queue: PythonObject, key: String) raises -> PythonObject:
    """Pop all queued ``(peer, message)`` entries addressed to *key*.

    Walks the queue backward so popping does not shift indices of
    unprocessed entries.  Returns a Python list of message strings in
    delivery order (last-enqueued first, matching ``drain()``'s original
    semantics).  Entries for other peers remain in *queue*.

    This pure queue-semantics function is unit-testable without a live
    ``WsConnection``; ``WsRoom.drain()`` is a thin wrapper around it.
    """
    var result = Python.evaluate("lambda: []")()
    var py_len = Python.evaluate("lambda lst: len(lst)")
    if Int(py=Python.int(py_len(queue))) == 0:
        return result

    var py_get = Python.evaluate("lambda lst, i: lst[i]")
    var py_pop = Python.evaluate("lambda lst, i: lst.pop(i)")
    var py_str = Python.evaluate("lambda s: str(s)")
    var py_append = Python.evaluate("lambda lst, x: lst.append(x)")

    var i = Int(py=Python.int(py_len(queue))) - 1
    while i >= 0:
        var entry = py_get(queue, PythonObject(i))
        var entry_peer = py_str(
            Python.evaluate("lambda t: t[0]")(entry)
        )
        if String(entry_peer) == key:
            _ = py_append(
                result,
                Python.evaluate("lambda t: str(t[1])")(entry),
            )
            _ = py_pop(queue, PythonObject(i))
        i -= 1
    return result


# ── WsRoom ─────────────────────────────────────────────────────────────────────


struct WsRoom(Movable):
    """A named WebSocket room with join / leave / broadcast / drain.

    Connections join by calling :meth:`join` with a borrowed
    ``WsConnection``; they leave with :meth:`leave`.
    :meth:`broadcast` enqueues a text message for all members.
    :meth:`drain` delivers queued messages to the calling connection.

    Fields:
        id: Room identifier (any string key).
    """

    var id: String

    def __init__(out self, var id: String):
        self.id = id^

    # ── membership ─────────────────────────────────────────────────────────

    def join(self, mut conn: WsConnection) raises:
        """Add *conn*'s peer address to this room's member list.

        The peer identity is ``ip:port``; duplicate joins of the
        same peer are stored verbatim (caller is responsible for
        avoiding duplicates).
        """
        var members = _room_members(self.id)
        var key = _peer_key(conn.peer_addr())
        var py_append = Python.evaluate("lambda lst, x: lst.append(x)")
        _ = py_append(members, PythonObject(key))

    def leave(self, mut conn: WsConnection) raises:
        """Remove *conn*'s peer from the member list of this room.

        If the peer appears multiple times only the first occurrence
        is removed.
        """
        var members = _room_members(self.id)
        var key = _peer_key(conn.peer_addr())
        var py_remove = Python.evaluate(
            "lambda lst, x: lst.remove(x) if x in lst else None"
        )
        _ = py_remove(members, PythonObject(key))

    def member_count(self) raises -> Int:
        """Return the current number of members in this room."""
        var members = _room_members(self.id)
        return Int(py=Python.int(
            Python.evaluate("lambda lst: len(lst)")(members)
        ))

    def members(self) raises -> PythonObject:
        """Return the raw member identity list (Python list of strings).

        The caller can inspect it with Python interop:
        ``len()``, ``Python.evaluate``, etc.
        """
        return _room_members(self.id)

    # ── messaging ──────────────────────────────────────────────────────────

    def broadcast(self, message: String) raises:
        """Enqueue *message* for every member in this room.

        The message is delivered when each member calls :meth:`drain`.
        All members receive the message including the sender — the
        sender can filter locally if needed.
        """
        var queue = _room_queue(self.id)
        var members = _room_members(self.id)
        var n = Int(py=Python.int(
            Python.evaluate("lambda lst: len(lst)")(members)
        ))
        if n == 0:
            return
        var py_get = Python.evaluate("lambda lst, i: lst[i]")
        var py_append = Python.evaluate("lambda lst, x: lst.append(x)")
        for i in range(n):
            var peer = py_get(members, PythonObject(i))
            _ = py_append(queue, Python.evaluate("lambda p, m: (p, m)")(
                peer, PythonObject(message)))

    def drain(self, mut conn: WsConnection) raises:
        """Deliver all queued messages addressed to *conn*'s peer.

        Messages are popped from the queue and sent via
        ``conn.send_text()``.  Errors during send are silently
        swallowed (the message is already dequeued).
        """
        var queue = _room_queue(self.id)
        var msgs = _pop_peer_messages(queue, _peer_key(conn.peer_addr()))
        var py_len = Python.evaluate("lambda lst: len(lst)")
        var py_get = Python.evaluate("lambda lst, i: lst[i]")
        var n = Int(py=Python.int(py_len(msgs)))
        for j in range(n):
            try:
                conn.send_text(String(py_get(msgs, PythonObject(j))))
            except:
                pass


def broadcast_to_room(room_id: String, message: String) raises:
    """Convenience: enqueue *message* for all members of *room_id*.

    All members receive the message.  Each member must call
    ``room.drain(conn)`` to actually deliver it.
    """
    var room = WsRoom(room_id)
    room.broadcast(message)
