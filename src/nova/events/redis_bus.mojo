"""Redis-backed cross-worker event fan-out for Nova.

``nova.events.bus.CrossProcessBus`` closes the multi-worker gap with UDP
multicast: an event emitted in one worker reaches handlers in the others.
It cannot leave the host (multicast is link-local) and needs a network
that carries multicast at all.  ``RedisBus`` answers the same question
over Redis Pub/Sub instead: same handler contract, same envelope, same
at-most-once delivery, but reaching any worker that can see the Redis
server — which is the one piece of infrastructure Nova already assumes
for cross-process state.

Typical wiring::

    from nova.events import RedisBus

    # Every worker, at startup:
    var bus = RedisBus("127.0.0.1", 6379, channel="nova.events")
    bus.on("order.*", handle_order_event)   # same callable as EventBus

    # In a handler on any worker:
    bus.publish("order.created", order_data)

    # Delivery is pulled, not pushed into a thread of ours (see below):
    bus.poll_once(100)

**Why there is no ``start()``.**  ``CrossProcessBus`` can own a receive
thread because its loop is written entirely in Python (socket, json,
fnmatch, callbacks).  Here the receiving end is a *Mojo* socket — the fd
lives inside ``RedisClient`` — and Mojo 1.0 has no ``std.threading``, so
nothing can tick a Mojo method from a background thread.  Rather than
re-implement RESP in Python beside the client we already have, the bus
hands delivery to whoever owns a loop:

- a worker can call ``poll_once`` around its own work, or let
  ``TaskScheduler.add_every`` do it on its pool;
- a dedicated consumer process calls ``drain`` in its own loop;
- tests call ``poll_once`` directly — no sleeping on a foreign thread.

What that costs is latency: a message waits for the next poll instead of
waking a thread.  What it buys is that receiving touches no Python at
all, and that a test can assert delivery deterministically.

**What it does not give you.**  Redis Pub/Sub persists nothing.  A worker
that is down, restarting, or merely between polls when the message goes
out will never see it — at-most-once, exactly like the UDP bus.  This is
a fan-out *signal* (WS room membership, SSE tick, cache invalidation),
not a work queue; durable delivery lives in ``nova.tasks``.
"""

from std.python import Python, PythonObject

from nova.events.bus import (
    _py_addr,
    _py_dict_get,
    _py_is_none,
    _py_list_len,
)
from nova.tasks.redis_client import RedisClient, SubscriptionMessage


# ── topic matching ────────────────────────────────────────────────────────

comptime _STAR: Byte = Byte(42)  # b'*'
comptime _QUESTION: Byte = Byte(63)  # b'?'


def _glob_match(pattern: String, topic: String) -> Bool:
    """Match *topic* against a glob pattern using ``*`` and ``?``.

    Written in Mojo on purpose: this runs per inbound message and the
    Python callback further down the same call is unavoidable.  Backtracking
    (``*`` remembers where it started) keeps it linear for the common
    ``prefix.*`` shapes.

    Deliberately smaller than Python's ``fnmatch``: character classes
    (``[a-z]``) are **not** supported.  Topics are dotted paths, and the
    alternatives were a Python call per pattern or re-implementing
    fnmatch's bracket grammar for a case nobody hits.
    """
    var patterns = pattern.unsafe_ptr()
    var topics = topic.unsafe_ptr()
    var p_len = pattern.byte_length()
    var t_len = topic.byte_length()
    var p = 0
    var t = 0
    var star_p = -1
    var star_t = 0

    while t < t_len:
        if p < p_len:
            var pc = patterns.unsafe_load(p)
            if pc == _QUESTION or pc == topics.unsafe_load(t):
                p += 1
                t += 1
                continue
            if pc == _STAR:
                star_p = p
                star_t = t
                p += 1
                continue
        if star_p >= 0:
            p = star_p + 1
            star_t += 1
            t = star_t
            continue
        return False

    while p < p_len and patterns.unsafe_load(p) == _STAR:
        p += 1
    return p == p_len


# ── Bus ───────────────────────────────────────────────────────────────────


struct RedisBus(Movable):
    """Fan events out to every worker over Redis Pub/Sub.

    Two connections, one purpose.  A subscribed Redis connection refuses
    ordinary commands, so publishing and receiving cannot share a socket;
    ``RedisBus`` opens one of each and keeps that boundary invisible.

    Every topic travels a single Redis *channel* with the topic inside the
    envelope, and pattern matching happens locally — the same arrangement
    ``CrossProcessBus`` uses for its multicast group, and for the same
    reason: subscribing never reconfigures the server, and one handler
    table serves all topics.
    """

    var _publisher: RedisClient
    var _subscriber: RedisClient
    var _callbacks: PythonObject  # dict[topic_pattern -> list[callable]]
    var _lock: PythonObject
    var _json: PythonObject
    var _channel: String
    var _closed: Bool

    def __init__(
        out self,
        host: String = "127.0.0.1",
        port: Int = 6379,
        channel: String = "nova.events",
    ) raises:
        """Open the bus on *channel*; fails loudly when Redis is absent.

        Args:
            host: Redis host every worker points at.
            port: Redis port.
            channel: Logical bus name.  Workers only hear each other when
                they share it — the multicast group's equivalent, not a
                per-topic subscription.
        """
        try:
            self._publisher = RedisClient.connect(host, port)
        except e:
            raise Error(
                "RedisBus: cannot reach Redis at "
                + host
                + ":"
                + String(port)
                + " — cross-worker events need Redis (or use "
                + "nova.events.CrossProcessBus): "
                + String(e)
            )
        try:
            self._subscriber = RedisClient.connect(host, port)
        except e:
            self._publisher.close()
            raise Error(
                "RedisBus: subscription connection failed: " + String(e)
            )
        self._callbacks = Python.dict()
        self._lock = Python.import_module("threading").Lock()
        self._json = Python.import_module("json")
        self._channel = channel
        self._closed = False
        try:
            _ = self._subscriber.subscribe(channel)
        except e:
            self._publisher.close()
            self._subscriber.close()
            raise Error("RedisBus: SUBSCRIBE " + channel + " failed: " + String(e))

    # ── Subscription API (mirrors EventBus / CrossProcessBus) ────────

    def on(mut self, topic_pattern: String, handler: PythonObject) raises:
        """Register *handler* for *topic_pattern* (``*`` and ``?`` wildcards).

        ``handler(topic, payload)`` receives the concrete topic and the
        published payload — identical to ``EventBus.on`` and
        ``CrossProcessBus.on``, so one callable can serve all three.
        """
        var _release = self._lock.release
        _ = self._lock.acquire()

        var existing = _py_dict_get(self._callbacks, topic_pattern)
        if _py_is_none(existing) == 1:
            var new_list = Python.list()
            _ = new_list.append(handler)
            self._callbacks[PythonObject(topic_pattern)] = new_list
        else:
            _ = existing.append(handler)
            self._callbacks[PythonObject(topic_pattern)] = existing

        _ = _release()

    def off(mut self, topic_pattern: String, handler: PythonObject) raises:
        """Remove a handler registered by :meth:`on` (no-op when absent)."""
        var _release = self._lock.release
        _ = self._lock.acquire()

        var existing = _py_dict_get(self._callbacks, topic_pattern)
        if _py_is_none(existing) == 1:
            _ = _release()
            return

        var remaining = Python.list()
        var handler_addr = _py_addr(handler)
        for i in range(_py_list_len(existing)):
            var h = existing[PythonObject(i)]
            if _py_addr(h) != handler_addr:
                _ = remaining.append(h)

        if _py_list_len(remaining) == 0:
            _ = self._callbacks.pop(
                PythonObject(topic_pattern), PythonObject(None)
            )
        else:
            self._callbacks[PythonObject(topic_pattern)] = remaining

        _ = _release()

    def handler_count(self) raises -> Int:
        """Total number of registered handlers."""
        var _release = self._lock.release
        _ = self._lock.acquire()
        var total: Int = 0
        var py_vals = Python.import_module("builtins").list(
            self._callbacks.values()
        )
        for i in range(_py_list_len(py_vals)):
            total += _py_list_len(py_vals[PythonObject(i)])
        _ = _release()
        return total

    # ── Publishing ───────────────────────────────────────────────────

    def publish(mut self, topic: String, payload: PythonObject) raises -> Int:
        """Fan *topic* + *payload* out; returns how many subscribers heard it.

        The count is Redis's answer *at that instant*, and zero is a real
        answer: nobody was listening, and nothing holds the message for a
        subscriber that turns up later.  The payload is JSON-serialised,
        so it must be JSON-friendly (dict / list / str / int / float /
        bool / None) — same constraint as ``CrossProcessBus.publish``.
        """
        var envelope = Python.dict()
        envelope[PythonObject("t")] = PythonObject(topic)
        envelope[PythonObject("p")] = payload
        var text = String(self._json.dumps(envelope))
        return self._publisher.publish(self._channel, text)

    # ── Delivery (caller-driven) ─────────────────────────────────────

    def poll_once(mut self, timeout_ms: Int = 100) raises -> Bool:
        """Receive and dispatch at most one message; False when none came.

        Blocks for up to *timeout_ms*, bounded by ``poll(2)`` on the
        socket: a quiet bus costs exactly that and never more.  Meant to be
        called by whoever owns a loop — see the module docstring for why
        the bus has no thread of its own.
        """
        var maybe = self._subscriber.read_subscription(timeout_ms)
        if maybe is None:
            return False
        self._dispatch(maybe.value())
        return True

    def read_envelope(
        mut self, timeout_ms: Int = 100
    ) raises -> Optional[String]:
        """Read one inbound envelope as raw JSON, without dispatching it.

        The handler table is Python, so a message that has to reach a Mojo
        object cannot travel through it — ``poll_once`` would hand it to
        callbacks that cannot touch Mojo state.  Callers that apply
        messages to Mojo state (``nova.http.sse_fanout``) read here and
        decode themselves.
        """
        var maybe = self._subscriber.read_subscription(timeout_ms)
        if maybe is None:
            return None
        if maybe.value().kind != "message":
            return None  # subscription acknowledgement, not an event
        return maybe.value().body

    def drain(
        mut self, max_messages: Int = 64, timeout_ms: Int = 100
    ) raises -> Int:
        """Dispatch messages until one quiet window; count handled.

        What makes "everything published so far" testable without
        sleeping: the sweep ends on the first *timeout_ms* with nothing
        to read, not on a guess about how many messages should arrive.
        """
        var handled = 0
        while handled < max_messages:
            if not self.poll_once(timeout_ms):
                break
            handled += 1
        return handled

    def _dispatch(mut self, msg: SubscriptionMessage) raises:
        """Deliver one push to every matching handler."""
        if msg.kind != "message":
            return  # subscription acknowledgement, not an event
        var decoded = self._json.loads(PythonObject(msg.body))
        var topic = String(decoded[PythonObject("t")])
        var payload = decoded[PythonObject("p")]

        # Snapshot under the lock, call outside it: a handler is allowed
        # to register or unregister from within itself.
        var _release = self._lock.release
        _ = self._lock.acquire()
        var snapshot = Python.list()
        var patterns = Python.import_module("builtins").list(
            self._callbacks.keys()
        )
        for i in range(_py_list_len(patterns)):
            var pat = patterns[PythonObject(i)]
            if _glob_match(String(pat), topic):
                var handlers = _py_dict_get(self._callbacks, String(pat))
                for j in range(_py_list_len(handlers)):
                    _ = snapshot.append(handlers[PythonObject(j)])
        _ = _release()

        # One bad handler must not cost the others their delivery — same
        # contract the UDP bus gives.
        for i in range(_py_list_len(snapshot)):
            try:
                _ = snapshot[PythonObject(i)](PythonObject(topic), payload)
            except:
                pass

    # ── Introspection / lifecycle ────────────────────────────────────

    def channel(self) -> String:
        """The Redis channel this bus publishes to."""
        return self._channel

    def subscriber_count(self) raises -> Int:
        """How many clients are subscribed to this channel right now.

        Answers the question ``publish``'s return value only answers
        after the fact: is anybody actually listening?  Read-only, and
        issued on the command connection because a subscribed one cannot
        carry ``PUBSUB``.
        """
        return self._publisher.subscriber_count(self._channel)

    def close(mut self):
        """Release both connections (idempotent, never raises).

        Explicit on purpose, and for the same reason ``RedisClient`` does
        not auto-close: move semantics let the source of a move outlive
        the destination, so closing from a destructor risks double-close.
        """
        if self._closed:
            return
        self._closed = True
        self._publisher.close()
        self._subscriber.close()
