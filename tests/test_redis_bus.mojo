"""Integration test for ``nova.events.RedisBus`` — cross-worker fan-out.

Requires a running ``redis-server`` (started by ``tests/run_tests.sh``
section 66d on port 6399; override with ``NOVA_REDIS_PORT``).

Each case uses its own Redis channel, so two bus instances standing in
for two workers never crosstalk.  Delivery is pulled with ``poll_once``
rather than waited for on a thread, which makes fan-out assertion
deterministic instead of sleep-based.

Assertions:
1. one publish reaches every worker subscribed to the channel (fan-out)
2. the payload dict survives JSON round-trip; topic is the concrete one
3. glob patterns match on the concrete topic; non-matching topics drop
4. off() removes a handler; a raising handler does not starve the rest
5. subscriber_count() tracks workers joining and leaving
6. **nothing is replayed to a late subscriber** — this transport is
   at-most-once, the same guarantee the UDP bus gives
7. publishing works while subscribed (the two connections do not collide)
8. poll_once on a quiet bus returns False inside its timeout budget
9. _glob_match semantics, including the one fnmatch feature it drops
10. a failed connect says *why*, naming Redis instead of failing vaguely
"""

from std.python import Python, PythonObject

from nova.events import RedisBus
from nova.events.redis_bus import _glob_match


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("Nova RedisBus test FAILED: " + msg)
    print("  ok:", msg)


def _redis_port() raises -> Int:
    var getenv = Python.evaluate("lambda k, d: __import__('os').environ.get(k, d)")
    return Int(py=getenv("NOVA_REDIS_PORT", "6399"))


def _dict() raises -> PythonObject:
    return Python.evaluate("lambda: dict()")()


def _py_len(x: PythonObject) raises -> Int:
    return Int(py=Python.evaluate("lambda x: len(x)")(x))


def _recorder() raises -> PythonObject:
    """Return [list, handler]; the handler appends [topic, payload]."""
    var rec = Python.list()
    var handler = Python.evaluate(
        "lambda rec: (lambda topic, payload: rec.append([topic, payload]))"
    )(rec)
    var pair = Python.list()
    _ = pair.append(rec)
    _ = pair.append(handler)
    return pair


def _thrower() raises -> PythonObject:
    return Python.evaluate(
        "lambda: (lambda topic, payload: (_ for _ in ()).throw(RuntimeError('boom')))"
    )()


def _clock() raises -> PythonObject:
    return Python.import_module("time")


# ── cases ─────────────────────────────────────────────────────────────────


def test_fanout_reaches_every_worker(host: String, port: Int) raises:
    """One publish, two workers subscribed — both get it (this is the point)."""
    var a = RedisBus(host, port, "rb:fanout")
    var b = RedisBus(host, port, "rb:fanout")
    var a_pair = _recorder()
    var b_pair = _recorder()
    a.on("order.*", a_pair[PythonObject(1)])
    b.on("order.*", b_pair[PythonObject(1)])
    _assert(a.subscriber_count() == 2, "two workers subscribed → NUMSUB 2")

    var reached = a.publish("order.created", PythonObject(1))
    _assert(reached == 2, "PUBLISH reports 2 receivers")

    _assert(a.drain() == 1, "worker A received exactly 1 message")
    _assert(b.drain() == 1, "worker B received the same message")
    var topic_a = String(a_pair[PythonObject(0)][PythonObject(0)][PythonObject(0)])
    var topic_b = String(b_pair[PythonObject(0)][PythonObject(0)][PythonObject(0)])
    _assert(topic_a == "order.created", "A saw the concrete topic")
    _assert(topic_b == "order.created", "B saw the same concrete topic")
    a.close()
    b.close()


def test_payload_round_trip(host: String, port: Int) raises:
    """A dict payload comes back with its values intact."""
    var bus = RedisBus(host, port, "rb:payload")
    var pair = _recorder()
    bus.on("user.*", pair[PythonObject(1)])

    var payload = _dict()
    payload["id"] = PythonObject(7)
    payload["name"] = PythonObject("ada")
    payload["tags"] = Python.evaluate("lambda: ['admin', 'beta']")()
    _ = bus.publish("user.created", payload)
    _assert(bus.drain() == 1, "message delivered")

    var got = pair[PythonObject(0)][PythonObject(0)][PythonObject(1)]
    _assert(_py_len(got) == 3, "payload kept all 3 keys")
    _assert(Int(py=got[PythonObject("id")]) == 7, "int value round-trips")
    _assert(String(got[PythonObject("name")]) == "ada", "str value round-trips")
    _assert(
        _py_len(got[PythonObject("tags")]) == 2, "list value round-trips"
    )
    bus.close()


def test_glob_matching_on_topic(host: String, port: Int) raises:
    """Patterns are matched locally against the concrete topic."""
    var bus = RedisBus(host, port, "rb:glob")
    var a_pair = _recorder()
    var b_pair = _recorder()
    bus.on("order.*", a_pair[PythonObject(1)])
    bus.on("user.created", b_pair[PythonObject(1)])

    _ = bus.publish("order.created", PythonObject(1))
    _ = bus.publish("order.paid", PythonObject(2))
    _ = bus.publish("user.created", PythonObject(3))
    _ = bus.publish("user.deleted", PythonObject(4))
    _assert(bus.drain() == 4, "all 4 messages delivered")

    _assert(_py_len(a_pair[PythonObject(0)]) == 2, "order.* matched 2 topics")
    _assert(_py_len(b_pair[PythonObject(0)]) == 1, "exact pattern matched 1")
    bus.close()


def test_off_and_failing_handlers(host: String, port: Int) raises:
    """A removed handler stops getting called; a raising one does not starve the rest."""
    var bus = RedisBus(host, port, "rb:off")
    var pair = _recorder()
    var handler = pair[PythonObject(1)]
    bus.on("x.*", handler)
    var boom = _thrower()
    bus.on("x.*", boom)
    _assert(bus.handler_count() == 2, "2 handlers registered")

    _ = bus.publish("x.one", PythonObject(1))
    _assert(bus.drain() == 1, "message dispatched despite the throwing handler")
    _assert(_py_len(pair[PythonObject(0)]) == 1, "surviving handler still ran")

    bus.off("x.*", handler)
    _assert(bus.handler_count() == 1, "off() removed just that handler")
    _ = bus.publish("x.two", PythonObject(2))
    _assert(bus.drain() == 1, "second message dispatched")
    _assert(_py_len(pair[PythonObject(0)]) == 1, "removed handler got nothing")
    bus.close()


def test_subscriber_count_tracks_workers(host: String, port: Int) raises:
    """Joining and leaving is observable — unlike a UDP group."""
    var a = RedisBus(host, port, "rb:count")
    _assert(a.subscriber_count() == 1, "first worker alone sees 1")
    var b = RedisBus(host, port, "rb:count")
    _assert(a.subscriber_count() == 2, "second worker raises it to 2")
    b.close()
    _assert(a.subscriber_count() == 1, "leaving worker lowers it to 1")
    a.close()


def test_nothing_is_replayed_to_late_subscribers(host: String, port: Int) raises:
    """The honest limit: Pub/Sub keeps nothing for anyone who missed it."""
    var publisher = RedisBus(host, port, "rb:late")
    _ = publisher.publish("cache.invalidated", PythonObject("x"))
    _assert(publisher.drain() == 1, "the online subscriber got it while connected")

    # A worker that comes up afterwards is *not* told what it missed.
    var late = RedisBus(host, port, "rb:late")
    var pair = _recorder()
    late.on("cache.*", pair[PythonObject(1)])
    _assert(late.poll_once(300) == False, "no backlog for a fresh subscriber")
    _assert(_py_len(pair[PythonObject(0)]) == 0, "late subscriber saw nothing")

    # Still works going forward — being late once is not being deaf.
    _ = publisher.publish("cache.invalidated", PythonObject("y"))
    _assert(late.drain() == 1, "new messages do reach the late joiner")
    late.close()
    publisher.close()


def test_publish_from_a_subscribed_bus(host: String, port: Int) raises:
    """Publishing cannot be blocked by our own subscription (2 sockets)."""
    var bus = RedisBus(host, port, "rb:echo")
    var pair = _recorder()
    bus.on("ping.*", pair[PythonObject(1)])
    var reached = bus.publish("ping.one", PythonObject("hello"))
    _assert(reached == 1, "own subscription counts as a receiver")
    _assert(bus.drain() == 1, "the publisher itself receives the broadcast")
    bus.close()


def test_quiet_poll_is_bounded(host: String, port: Int) raises:
    """A quiet bus makes poll_once return False inside its timeout budget."""
    var bus = RedisBus(host, port, "rb:quiet")
    var time = _clock()
    var before = Float64(py=time.monotonic())
    var got = bus.poll_once(250)
    var elapsed = Float64(py=time.monotonic()) - before
    _assert(got == False, "quiet bus → False")
    _assert(elapsed < 1.5, "quiet poll returned inside its budget")
    bus.close()


def test_glob_match_semantics() raises:
    """_glob_match: ``*`` and ``?`` yes, character classes no (documented)."""
    _assert(_glob_match("order.*", "order.created"), "* spans the tail")
    _assert(_glob_match("*.created", "order.created"), "* spans the head")
    _assert(_glob_match("*", "anything"), "* alone matches everything")
    _assert(_glob_match("a.?.c", "a.b.c"), "? matches one character")
    _assert(not _glob_match("a.?.c", "a.bb.c"), "? matches exactly one")
    _assert(_glob_match("user.created", "user.created"), "exact match")
    _assert(not _glob_match("order.*", "orders.created"), "no partial prefix")
    _assert(not _glob_match("order.created", "order.created.eager"), "no tail")
    _assert(
        not _glob_match("order.[123]", "order.1"),
        "character classes are NOT supported (fnmatch would match)",
    )
    _assert(
        _glob_match("a*b*c", "aXbYc"),
        "backtracking: the first star gives back what it ate",
    )
    _assert(
        not _glob_match("a*b*c", "aXbXcX"),
        "a middle-star match must still line up the tail",
    )
    _assert(
        _glob_match("a*", "a"),
        "a bare trailing star matches an exhausted topic",
    )


def test_unreachable_redis_is_named(port: Int) raises:
    """A failed connect says Redis is missing, and points at the alternative."""
    var msg = "no error raised"
    try:
        # Port 1 is privileged: nothing listens, and connect is refused.
        var bus = RedisBus("127.0.0.1", 1, "rb:none")
        bus.close()
    except e:
        msg = String(e)
    _assert(msg != "no error raised", "unreachable Redis raises")
    _assert(msg.find("RedisBus") >= 0, "error names the component")
    _assert(msg.find("CrossProcessBus") >= 0, "error names the alternative")



def main() raises:
    var host = "127.0.0.1"
    var port = _redis_port()

    test_glob_match_semantics()
    test_unreachable_redis_is_named(port)
    test_fanout_reaches_every_worker(host, port)
    test_payload_round_trip(host, port)
    test_glob_matching_on_topic(host, port)
    test_off_and_failing_handlers(host, port)
    test_subscriber_count_tracks_workers(host, port)
    test_nothing_is_replayed_to_late_subscribers(host, port)
    test_publish_from_a_subscribed_bus(host, port)
    test_quiet_poll_is_bounded(host, port)

    print("RedisBus 集成测试全部通过")
