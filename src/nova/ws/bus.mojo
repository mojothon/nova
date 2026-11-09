"""Cross-process fan-out for WS rooms — pure Mojo, over Redis pub/sub.

Why this module exists: a :class:`WsRoom` lives inside a hub handler,
and handler state may only be touched from a callback (flare serialises
them, which is why the room needs no locks). That rules out the obvious
shape — a thread polling Redis and pushing into the room — because such
a thread is not a callback, and reaching into the room from outside one
is exactly what the serialisation protects against.

So the hub's own loop is the only place that can both learn something
from outside and hand it to the room. Until flare 0.3 every callback on
that loop needed a peer to act first (``on_open`` / ``on_message`` /
``on_close``), which left the case that actually matters unreachable:
worker A has someone talking, worker B's room is only *listening*, and
a listening room generates no callbacks at all. ``WsRoomBus`` is the
wiring for ``on_tick`` — the hub's periodic callback, which fires
without any peer doing anything::

    struct ChatHub(WsHubHandler):
        var bus: WsRoomBus

        def __init__(out self, var bus: WsRoomBus):
            self.bus = bus^

        def on_open(mut self, hub: WsHubRef, peer_id: Int) raises:
            self.bus.join(hub, peer_id)

        def on_message(
            mut self, hub: WsHubRef, peer_id: Int, frame: WsFrame,
        ) raises:
            if frame.opcode == WsOpcode.TEXT:
                _ = self.bus.say(frame.text_payload())

        def on_close(mut self, hub: WsHubRef, peer_id: Int) raises:
            self.bus.leave(peer_id)

        def on_tick(mut self, hub: WsHubRef) raises:
            _ = self.bus.pump()

Serve that with ``WsHubConfig(..., handler_tick_ms=25)``. Without it
``on_tick`` never fires and the bus behaves exactly like a plain room:
peers still see each other locally, they just stop hearing the other
workers. ``handler_tick_ms`` is the hub-wide interval, so it is also the
worst-case delay before a message from another worker reaches a room
that is doing nothing.

Delivery is at-most-once, because Redis pub/sub stores nothing: a worker
that subscribes after a message was published never sees it. That is the
right trade for a live room (a message that could not be delivered is
not worth delivering late) and the wrong one for anything that must not
be lost — use ``nova.tasks`` for that.

Self-filtering: a worker publishes on one connection and subscribes on
another, and Redis hands every subscriber its own publish too. Each bus
therefore carries an ``origin`` (its Redis ``CLIENT ID``) and drops
pushes that carry it, which is why :meth:`WsRoomBus.say` can broadcast
locally *immediately* and still not deliver twice when the echo comes
back on the next tick.
"""

from std.collections import List
from std.ffi import c_int

from json.prelude import Value, dumps, loads

from flare.ws import WsHubRef

from nova.tasks.redis_client import RedisClient, _wait_readable

from .room import WsRoom

comptime DEFAULT_ROOM_CHANNEL: String = "nova:ws:rooms"

# A pump is bounded. The tick runs on an owner thread that is also that
# peer's socket reader, so draining an unbounded backlog would starve the
# very connections it is delivering to; whatever is left waits for the
# next tick, one ``handler_tick_ms`` away.
comptime _MAX_PER_PUMP: Int = 64


def _room_text(body: String, room_id: String, origin: String) -> String:
    """Room text from a pub/sub body, or "" for anything not meant for us.

    Three things come back empty, and all three are drops rather than
    errors — one bad or irrelevant push must not take the room down with
    it, and the tick that called this has other peers waiting on it:

    - a body that is not an object, or not the JSON we publish;
    - one naming another room: every room shares one channel, because a
      channel per room would mean a subscription per room per worker;
    - one carrying our own origin: Redis echoes a publish back to its
      sender, and :meth:`WsRoomBus.say` has already delivered it here.
    """
    # Everything below works on one local document: a ``json.Value`` is
    # not implicitly copyable, so passing it to a helper hands over
    # something already broken rather than a copy.
    try:
        var doc = loads(body)
        if not doc.is_object():
            return ""
        var keys = doc.object_keys()
        var seen = 0
        for i in range(len(keys)):
            if keys[i] == "room" or keys[i] == "origin" or keys[i] == "text":
                seen += 1
        if seen < 3:
            return ""
        var room_v = doc["room"]
        var origin_v = doc["origin"]
        var text_v = doc["text"]
        if not room_v.is_string():
            return ""
        if not origin_v.is_string():
            return ""
        if not text_v.is_string():
            return ""
        if room_v.string_value() != room_id:
            return ""
        if origin_v.string_value() == origin:
            return ""
        return text_v.string_value()
    except e:
        return ""


struct WsRoomBus(Copyable, Movable):
    """A :class:`WsRoom` that also hears the other workers.

    Callback-bound, like the room it wraps: call every method here from
    inside a ``WsHubHandler`` callback. :meth:`pump` belongs in
    ``on_tick`` — that is the point of it.

    Two Redis connections, because RESP2 will not accept a command on a
    subscribed one: ``pub_fd`` publishes, ``sub_fd`` only receives.

    Copies share the two sockets (the fields are plain descriptors) and
    nothing closes them: the bus belongs to the process for as long as
    the hub serves, and a copy that closed a socket still in use would
    be a worse surprise than a leaked one.
    """

    var room: WsRoom
    var channel: String
    var origin: String
    var pub_fd: c_int
    var sub_fd: c_int

    def __init__(
        out self,
        var room: WsRoom,
        var channel: String,
        var origin: String,
        pub_fd: c_int,
        sub_fd: c_int,
    ):
        self.room = room^
        self.channel = channel^
        self.origin = origin^
        self.pub_fd = pub_fd
        self.sub_fd = sub_fd

    @staticmethod
    def connect(
        room_id: String,
        channel: String = "nova:ws:rooms",
        host: String = "127.0.0.1",
        port: Int = 6379,
    ) raises -> WsRoomBus:
        """Open the two connections and subscribe *room_id*'s bus.

        Args:
            room_id: Room this worker's peers join (also carried in every
                push, so one channel can serve many rooms).
            channel: Redis channel; the default is
                ``DEFAULT_ROOM_CHANNEL``.
            host: Redis host.
            port: Redis port.

        Returns:
            A bus whose room is empty until peers :meth:`join` it.

        Raises:
            Error: If Redis cannot be reached, or rejects ``SUBSCRIBE``
                or ``CLIENT ID``.
        """
        var pub = RedisClient.connect(host, port)
        var sub = RedisClient.connect(host, port)
        var origin = String(pub.client_id())
        _ = sub.subscribe(channel)
        var room = WsRoom(room_id)
        # ``channel`` is a borrowed parameter, so it cannot be transferred
        # out of — copy it into the field instead.
        return WsRoomBus(room^, String(channel), origin^, pub.fd(), sub.fd())

    # ── membership ────────────────────────────────────────────────────────

    def join(mut self, hub: WsHubRef, peer_id: Int) raises:
        """Admit *peer_id* to this worker's room (from ``on_open``)."""
        self.room.join(hub, peer_id)

    def leave(mut self, peer_id: Int) raises:
        """Drop *peer_id* from this worker's room (from ``on_close``)."""
        self.room.leave(peer_id)

    def member_count(self) raises -> Int:
        """Peers of *this worker* in this room."""
        return self.room.member_count()

    # ── messaging ─────────────────────────────────────────────────────────

    def say(mut self, text: String) raises -> Int:
        """Deliver *text* here at once and to the other workers on their
        next tick; returns how many local peers got it.

        Local first, remote second: the peers on this worker should not
        wait for a Redis round-trip to hear someone sitting next to
        them, and the echo that comes back is recognised (by ``origin``)
        and dropped rather than delivered twice.
        """
        var local = self.room.broadcast(text)
        var doc = loads("{}")
        doc.set("room", Value(self.room.id))
        doc.set("origin", Value(self.origin))
        doc.set("text", Value(text))
        var pub = RedisClient.from_fd(self.pub_fd)
        _ = pub.publish(self.channel, dumps(doc))
        return local

    def drain(mut self) raises -> List[String]:
        """Take what the other workers have said, without blocking.

        Returns the texts meant for this room, in arrival order, and
        leaves the rest for the next tick. Only :meth:`pump` normally
        needs this; it is separate so the decoding can be exercised
        without a hub (see ``tests/test_ws.mojo``, which drives it
        against a live Redis on the section-66 port).
        """
        var sub = RedisClient.from_fd(self.sub_fd)
        var out = List[String]()
        var scanned = 0
        while scanned < _MAX_PER_PUMP:
            # Poll first: read_subscription() would block on an empty
            # socket, and a tick is not allowed to wait.
            if _wait_readable(self.sub_fd, 0) != 1:
                break
            var push = sub.read_subscription(0)
            scanned += 1
            if push.value().kind != "message":
                continue
            var text = _room_text(
                push.value().body, self.room.id, self.origin
            )
            if text.byte_length() > 0:
                out.append(text)
        return out^

    def pump(mut self) raises -> Int:
        """Hand the room whatever arrived; returns deliveries.

        This is what goes in ``on_tick``. It is the whole reason a room
        that is doing nothing can still hear the other workers: nothing
        about a silent room produces a callback, but the hub's tick does.
        """
        var pending = self.drain()
        var delivered = 0
        for i in range(len(pending)):
            delivered += self.room.broadcast(pending[i])
        return delivered
