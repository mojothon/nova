"""WsRoomBus decoding and self-filtering, forged through a socketpair.

The bus is what lets a room in one worker hear a peer speaking in
another, and the part of it worth pinning is not the sockets — it is
what it decides to deliver. That is tested here with neither Redis nor a
hub: the pushes are RESP2 frames written into the far end of a
socketpair, and the bus reads them exactly as it would in production.

Pinned:

1. another worker's message for this room is delivered;
2. our own is not. Redis echoes a publish back to its sender, and
   ``say()`` has already delivered it locally, so delivering the echo
   would double every message in the room;
3. another room's is not — every room shares one channel;
4. a push that is not our JSON is dropped rather than raised. A tick
   runs on an owner thread with other peers waiting behind it, so one
   bad frame must not take the callback down;
5. two pushes keep their order;
6. an empty socket returns immediately instead of blocking (a tick may
   not wait — the poll before the read is what guarantees that);
7. a backlog is bounded (64 per pump): the tick runs on the same thread
   that reads one peer's socket, so an unbounded drain would starve it;
8. ``say()`` publishes one RESP array whose document carries room /
   origin / text;
9. ``connect()`` raises instead of handing back a bus when Redis is not
   there — and, as much to the point, compiles (see the case itself).
"""

from std.python import Python, PythonObject

from json.prelude import Value, dumps, loads

from flare.ws import WsFrame, WsOpcode

from nova.tasks.redis_client import RedisClient
from nova.ws import WsHubConfig, WsHubHandler, WsHubRef, WsRoom, WsRoomBus

comptime _ROOM: String = "lobby"
comptime _CHANNEL: String = "nova:ws:rooms"
comptime _MINE: String = "42"  # this bus's origin
comptime _THEIRS: String = "43"  # another worker's origin


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("Nova WS room bus test FAILED: " + msg)
    print("  ok:", msg)


def _pair() raises -> PythonObject:
    """A socketpair as [bus_end, peer_end]; both kept alive by callers."""
    return Python.import_module("socket").socketpair()


def _send(peer: PythonObject, raw: String) raises:
    """Write *raw* bytes to the peer end (str.encode → bytes)."""
    _ = peer.sendall(PythonObject(raw).encode())


def _body(room: String, origin: String, text: String) raises -> String:
    """One bus document, as ``say()`` writes it."""
    var doc = loads("{}")
    doc.set("room", Value(room))
    doc.set("origin", Value(origin))
    doc.set("text", Value(text))
    return dumps(doc)


def _push(body: String) -> String:
    """One RESP2 pub/sub push, byte for byte as Redis writes it."""
    return (
        "*3\r\n$7\r\nmessage\r\n$"
        + String(_CHANNEL.byte_length())
        + "\r\n"
        + _CHANNEL
        + "\r\n$"
        + String(body.byte_length())
        + "\r\n"
        + body
        + "\r\n"
    )


def _bus_with(raw: String, held: PythonObject) raises -> WsRoomBus:
    """A bus whose subscription socket already has *raw* waiting on it.

    The publishing socket is the same pair: ``say()`` is the only thing
    that writes to it and it is checked by reading the peer end back.
    """
    var pair = _pair()
    held._nova_test_pair = pair
    var fd = Int32(Int(py=pair[0].fileno()))
    var bus = WsRoomBus(WsRoom(_ROOM), _CHANNEL, _MINE, fd, fd)
    _send(pair[1], raw)
    held._nova_test_pair = pair
    return bus^


def test_delivers_another_workers_message() raises:
    var held = Python.import_module("builtins")  # 1.2: list 持有不保活 fd,改用 builtins 锚定
    var bus = _bus_with(_push(_body(_ROOM, _THEIRS, "hello")), held)
    var out = bus.drain()
    _assert(len(out) == 1, "another worker's message for this room arrives")
    _assert(out[0] == "hello", "and it arrives as the text that was sent")


def test_drops_its_own_echo() raises:
    var held = Python.import_module("builtins")  # 1.2: list 持有不保活 fd,改用 builtins 锚定
    var bus = _bus_with(_push(_body(_ROOM, _MINE, "hello")), held)
    _assert(len(bus.drain()) == 0, "our own echo is dropped, not doubled")


def test_drops_another_room() raises:
    var held = Python.import_module("builtins")  # 1.2: list 持有不保活 fd,改用 builtins 锚定
    var bus = _bus_with(_push(_body("other", _THEIRS, "hello")), held)
    _assert(len(bus.drain()) == 0, "another room's message is dropped")


def test_drops_bad_payloads() raises:
    var held = Python.import_module("builtins")  # 1.2: list 持有不保活 fd,改用 builtins 锚定
    var not_json = _bus_with(_push("not json at all"), held)
    _assert(len(not_json.drain()) == 0, "a push that is not JSON is dropped")
    var empty = _bus_with(_push("{}"), held)
    _assert(len(empty.drain()) == 0, "a push missing every field is dropped")
    var cut = _bus_with(_push("{\"room\":\"lobby\",\"origin\":\"43\""), held)
    _assert(len(cut.drain()) == 0, "a truncated document is dropped")
    var array = _bus_with(_push("[1,2,3]"), held)
    _assert(
        len(array.drain()) == 0,
        "a push that is an array rather than an object is dropped",
    )


def test_keeps_order() raises:
    var held = Python.import_module("builtins")  # 1.2: list 持有不保活 fd,改用 builtins 锚定
    var raw = (
        _push(_body(_ROOM, _THEIRS, "one"))
        + _push(_body(_ROOM, "44", "two"))
        + _push(_body("other", "45", "three"))
    )
    var ordered = _bus_with(raw, held)
    var out = ordered.drain()
    var joined = ""
    for i in range(len(out)):
        joined += out[i]
    _assert(len(out) == 2, "pushes are filtered (3 sent, 2 for this room)")
    _assert(joined == "onetwo", "and the survivors keep their order")


def test_empty_socket_returns_immediately() raises:
    var held = Python.import_module("builtins")  # 1.2: list 持有不保活 fd,改用 builtins 锚定
    var bus = _bus_with("", held)
    _assert(len(bus.drain()) == 0, "an idle socket drains to nothing (no block)")


def test_backlog_is_bounded() raises:
    var held = Python.import_module("builtins")  # 1.2: list 持有不保活 fd,改用 builtins 锚定
    var raw = ""
    for i in range(80):
        raw += _push(_body(_ROOM, _THEIRS, String(i)))
    var flooded = _bus_with(raw, held)
    _assert(
        len(flooded.drain()) == 64,
        "a pump takes at most 64 pushes; the rest wait for the next tick",
    )


def test_say_publishes_one_document() raises:
    var held = Python.import_module("builtins")  # 1.2: list 持有不保活 fd,改用 builtins 锚定
    var pair = _pair()
    held._nova_test_pair = pair
    var fd = Int32(Int(py=pair[0].fileno()))
    var bus = WsRoomBus(WsRoom(_ROOM), _CHANNEL, _MINE, fd, fd)
    # PUBLISH is a command: it writes and then waits for the reply, so a
    # reply has to be waiting — against a real Redis the server sends it,
    # here it has to be planted first or say() blocks for good.
    _send(pair[1], ":1\r\n")
    _ = bus.say("hello")
    # Read back what was published the same way the other tests read
    # forged input: the parser is the only piece that knows RESP.
    var reader = RedisClient.from_fd(Int32(Int(py=pair[1].fileno())))
    var reply = reader._read_reply()
    _assert(len(reply.items) == 3, "PUBLISH goes out as a 3-element array")
    _assert(reply.items[0] == "PUBLISH", "and it is a PUBLISH")
    _assert(reply.items[1] == _CHANNEL, "on the room channel")
    var doc = loads(reply.items[2])
    _assert(doc["room"].string_value() == _ROOM, "the document carries the room")
    _assert(doc["origin"].string_value() == _MINE, "and our origin")
    _assert(doc["text"].string_value() == "hello", "and the text")


struct TickRoomHub(WsHubHandler):
    """A room wired to the hub's periodic callback.

    Not served here — compiling it is the point. It is the witness that
    ``on_tick`` exists on the flare this was built against: without a
    callback that fires while no peer is doing anything, a room that is
    only listening never learns what the other workers said, which is
    the entire reason this bus exists.
    """

    var bus: WsRoomBus

    def __init__(out self, var bus: WsRoomBus):
        self.bus = bus^

    def on_open(mut self, hub: WsHubRef, peer_id: Int) raises:
        self.bus.join(hub, peer_id)

    def on_message(
        mut self, hub: WsHubRef, peer_id: Int, frame: WsFrame
    ) raises:
        if frame.opcode == WsOpcode.TEXT:
            _ = self.bus.say(frame.text_payload())

    def on_close(mut self, hub: WsHubRef, peer_id: Int) raises:
        self.bus.leave(peer_id)

    def on_tick(mut self, hub: WsHubRef) raises:
        _ = self.bus.pump()


def test_hub_config_carries_handler_tick() raises:
    """The knob the bus depends on is really there (flare >= 0.3)."""
    var cfg = WsHubConfig(handler_tick_ms=25)
    _assert(
        cfg.handler_tick_ms == 25,
        "WsHubConfig takes handler_tick_ms (the on_tick interval)",
    )
    var off = WsHubConfig()
    _assert(
        off.handler_tick_ms == 0,
        "and it defaults to 0 — off, so a plain room is unchanged",
    )


def test_connect_raises_when_redis_is_not_there() raises:
    """``connect()`` must fail loudly, and must compile.

    It is the only constructor a caller reaches for, and nothing else in
    this file instantiates it — every other case builds a bus over a
    socketpair, because that is what makes the delivery rules assertable.
    So its body was never instantiated by any test, which is how a
    transfer out of a borrowed parameter sat in it until ``mojo precompile
    nova`` (which type-checks without instantiating callers) finally
    looked. Instantiating it here is what keeps that from returning; a
    closed port is the cheapest way to do it without a server.
    """
    var raised = False
    try:
        _ = WsRoomBus.connect(_ROOM, host="127.0.0.1", port=1)
    except:
        raised = True
    _assert(
        raised,
        "connect() raises when Redis refuses the connection",
    )


def test_empty_text_dropped_and_backlog_carries_over() raises:
    """An empty text is not a message, and the backlog rolls over.

    A push whose ``text`` is the empty string is dropped by ``drain`` —
    appending it would hand the room a phantom frame every tick.  And
    ``drain`` takes at most ``_MAX_PER_PUMP`` pushes *per tick*: the
    rest stay on the socket for the next one.  Only asserting the first
    drain's 64 cannot tell "took 64, left 16" from "took everything and
    counted wrong" — the second drain must see exactly the remainder.
    """
    var held = Python.import_module("builtins")  # 1.2: list 持有不保活 fd,改用 builtins 锚定

    # 1. An empty text is dropped, not delivered.
    var silent = _bus_with(_push(_body(_ROOM, _THEIRS, "")), held)
    _assert(
        len(silent.drain()) == 0,
        "an empty-text push is dropped, not a phantom frame",
    )

    # 2. The backlog rolls over to the next tick.
    var raw = ""
    for i in range(80):
        raw += _push(_body(_ROOM, _THEIRS, String(i)))
    var bus = _bus_with(raw, held)
    var first = bus.drain()
    _assert(
        len(first) == 64,
        "the first tick takes at most 64 pushes, got " + String(len(first)),
    )
    var rest = bus.drain()
    _assert(
        len(rest) == 16,
        "the next tick sees exactly the remainder, got " + String(len(rest)),
    )


def main() raises:
    var passed = 0
    var total = 11

    test_delivers_another_workers_message()
    passed += 1
    test_drops_its_own_echo()
    passed += 1
    test_drops_another_room()
    passed += 1
    test_drops_bad_payloads()
    passed += 1
    test_keeps_order()
    passed += 1
    test_empty_socket_returns_immediately()
    passed += 1
    test_backlog_is_bounded()
    passed += 1
    test_say_publishes_one_document()
    passed += 1
    test_empty_text_dropped_and_backlog_carries_over()
    passed += 1
    test_hub_config_carries_handler_tick()
    passed += 1
    test_connect_raises_when_redis_is_not_there()
    passed += 1

    print("")
    print("ws room bus: " + String(passed) + "/" + String(total) + " passed")
    if passed < total:
        raise Error("some ws room bus tests FAILED")
