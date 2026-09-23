"""WebSocket rooms for Nova (hub model, flare >= 0.2) — pure Mojo.

``WsRoom`` is a named room meant to live inside a
:class:`flare.ws.WsHubHandler` implementation.  Membership is tracked
by the hub's integer ``peer_id`` (a real connection identity, not an
``ip:port`` string); broadcasts are pushed straight through a
:class:`WsHubRef` — there is no drain protocol, and no Python bridge.

Threading model
---------------
Flare's hub serialises all handler callbacks (``on_open`` /
``on_message`` / ``on_close``) with an internal mutex, and this room is
a *callback-bound* type: call ``join`` / ``leave`` / ``broadcast`` only
from inside a handler callback.  Because callbacks never run
concurrently, the room needs no locks of its own.

An important consequence: this module is intentionally pure Mojo.  Hub
callbacks run on per-peer OS threads that flare starts directly via
``pthread_create``; calling into the Python runtime from such a thread
crashes the interpreter (verified on Python 3.14), so a room can never
keep its state in a ``sys`` dict the way older Nova integrations did.

Cross-thread pushes (e.g. an HTTP handler that wants to push to *every*
peer) should use the thread-safe ``WsHubRef`` directly — ``send_text`` /
``broadcast_text`` are safe from any thread.

Usage::

    from nova.ws import (
        WsRoom, WsHub, WsHubConfig, WsHubHandler, WsHubRef,
        WsFrame, WsOpcode,
    )
    from flare.net import SocketAddr

    struct ChatHub(WsHubHandler):
        var room: WsRoom

        def __init__(out self, var room: WsRoom):
            self.room = room^

        def on_open(mut self, hub: WsHubRef, peer_id: Int) raises:
            # Peer registered — admit it to the room.
            self.room.join(hub, peer_id)

        def on_message(
            mut self, hub: WsHubRef, peer_id: Int, frame: WsFrame
        ) raises:
            if frame.opcode == WsOpcode.TEXT:
                _ = self.room.broadcast(frame.text_payload())

        def on_close(mut self, hub: WsHubRef, peer_id: Int) raises:
            # Peer gone — prune it; it can no longer be delivered to.
            self.room.leave(peer_id)

Delivery is deliver-or-drop: ``broadcast`` snapshots the member list
and calls ``send_text`` per member; a peer that just closed, or whose
outbound queue is full, is skipped instead of erroring.  ``on_close``
is invoked after the peer's slot is already unregistered, so a pruned
peer is never delivered to afterwards.

Server-driven heartbeats exist but are **off unless configured**:
``WsHubConfig.heartbeat_ms`` defaults to ``0``, and only then is a dead
but open peer pruned when its read/write fails, which also triggers
``on_close`` → ``leave``. See ``nova.ws.WsHeartbeat`` for the policy and
its ``to_hub_config()``.
"""

from std.collections import List

from flare.ws import WsHubRef


struct WsRoom(Copyable, Movable):
    """A named WebSocket room over the flare WS hub.

    Callback-bound: use this only from inside a ``WsHubHandler``
    callback (flare serialises callbacks, so no locks are needed).
    Cross-thread pushes to all peers go through ``WsHubRef`` instead.

    Fields:
        id: Room identifier (any string key).
    """

    var id: String
    var members: List[Int]
    var core_addr: Int

    def __init__(out self, var id: String):
        self.id = id^
        self.members = List[Int]()
        self.core_addr = 0

    # ── membership ─────────────────────────────────────────────────────────

    def join(mut self, hub: WsHubRef, peer_id: Int) raises:
        """Add *peer_id* to this room (idempotent).

        Call from ``WsHubHandler.on_open`` (or ``on_message`` for
        app-level room admission).  The first join also remembers the
        hub's core address so later broadcasts can push without taking
        the callback's ``hub`` parameter.
        """
        if self.core_addr == 0:
            self.core_addr = hub.core_addr
        for i in range(len(self.members)):
            if self.members[i] == peer_id:
                return
        self.members.append(peer_id)

    def leave(mut self, peer_id: Int) raises:
        """Remove *peer_id* from this room (no-op if absent).

        Call from ``WsHubHandler.on_close``.  The peer's slot is already
        unregistered by the time ``on_close`` runs, so no delivery is
        attempted for it afterwards.
        """
        for i in range(len(self.members)):
            if self.members[i] == peer_id:
                _ = self.members.pop(i)
                return

    def member_count(self) raises -> Int:
        """Number of peers currently in this room."""
        return len(self.members)

    def peer_ids(self) raises -> List[Int]:
        """Copy of the member peer ids in this room."""
        var out = List[Int]()
        for i in range(len(self.members)):
            out.append(self.members[i])
        return out^

    # ── messaging ──────────────────────────────────────────────────────────

    def broadcast(mut self, message: String) -> Int:
        """Push *message* to every member; returns deliveries.

        Deliver-or-drop: peers that just disconnected or whose outbound
        queue is full are skipped.  Returns 0 when no peer has joined
        yet (no hub attached).
        """
        if self.core_addr == 0 or len(self.members) == 0:
            return 0
        var hub = WsHubRef(self.core_addr)
        var delivered = 0
        for i in range(len(self.members)):
            if hub.send_text(self.members[i], message):
                delivered += 1
        return delivered
