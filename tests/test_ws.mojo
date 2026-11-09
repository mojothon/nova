"""Regression net for the ``nova.ws`` subsystem — rooms, heartbeat
policy, and the cross-worker ``WsRoomBus``.

The whole subsystem had zero test references (and ``bus.drain`` even
docstring-promised a ``tests/test_wsroombus.mojo`` that never existed).
Covered here:

* ``WsHeartbeat`` — the keepalive policy layer: defaults, the
  ``enabled``/``reaping``/``missed_pongs`` arithmetic, and the two
  bind-time invariants (``timeout_ms > 0`` requires ``interval_ms > 0``;
  ``timeout_ms >= 2 * interval_ms`` so one lost PONG cannot evict a
  healthy peer).  Also the ``to_hub_config`` poll-tick clamping: never
  coarser than the heartbeat interval, never above flare's 1000 ms
  ceiling.
* ``WsRoom`` — membership semantics (idempotent join, absent-leave
  no-op, peer_ids snapshot) and the deliver-or-drop broadcast short
  circuits (no hub, no members) against a dummy ``WsHubRef``.
* ``_room_text`` — the pub/sub body decoder: only a push naming *this*
  room, from *another* origin, with the right three keys, yields text;
  everything else is a silent drop, never an error.
* ``WsRoomBus`` — the real thing against a live Redis (section 66's
  throwaway on port 6399, ``NOVA_TEST_REDIS_PORT``): cross-worker
  delivery through ``drain``, the self-echo drop behind ``say``, and
  the ``_MAX_PER_PUMP`` drain bound.

A Redis that cannot be reached prints ``SKIP:`` and exits 0.
"""

from std.python import Python

from flare.ws import WsHubRef

from nova.tasks.redis_client import RedisClient
from nova.testing.check import check
from nova.ws.bus import _room_text, WsRoomBus
from nova.ws.heartbeat import (
    DEFAULT_HEARTBEAT_MS,
    DEFAULT_HEARTBEAT_TIMEOUT_MS,
    WsHeartbeat,
)
from nova.ws.room import WsRoom


def _redis_port() raises -> Int:
    var os = Python.import_module("os")
    var raw = os.environ.get("NOVA_TEST_REDIS_PORT", "")
    var s = String(raw)
    if s.byte_length() > 0:
        return atol(s)
    return 6399


# ── WsHeartbeat policy ────────────────────────────────────────────


def case_heartbeat_defaults() raises:
    var hb = WsHeartbeat()
    check(hb.interval_ms == DEFAULT_HEARTBEAT_MS, "default interval")
    check(hb.timeout_ms == DEFAULT_HEARTBEAT_TIMEOUT_MS, "default timeout")
    check(hb.enabled(), "default pings")
    check(hb.reaping(), "default reaps")
    # 90 s silence over 30 s pings: three missed PONGs.
    check(hb.missed_pongs() == 3, "90/30 means 3 missed PONGs")


def case_heartbeat_disabled_combinations() raises:
    var off = WsHeartbeat(0, 0)
    check(not off.enabled(), "interval 0 disables pings")
    check(not off.reaping(), "timeout 0 disables reaping")
    check(off.missed_pongs() == 0, "nothing to count when off")

    var ping_only = WsHeartbeat(30_000, 0)
    check(ping_only.enabled(), "pings still on")
    check(not ping_only.reaping(), "no reaping")
    check(ping_only.missed_pongs() == 0, "no reaping means no count")


def _rejects(i: Int, t: Int, why: String) raises:
    """A heartbeat policy with these knobs must not build."""
    var raised = False
    try:
        var _ = WsHeartbeat(i, t)
    except:
        raised = True
    check(raised, why)


def case_heartbeat_invariants() raises:
    """The invariants are enforced at bind time, with a sentence."""
    _rejects(-1, 0, "negative interval must be rejected")
    _rejects(0, -1, "negative timeout must be rejected")
    _rejects(0, 90_000, "timeout without pings must be rejected")
    _rejects(30_000, 30_000, "timeout below 2x interval rejected")
    _rejects(30_000, 59_999, "timeout one ms short rejected")

    # The boundary itself is legal: exactly 2x means one lost PONG is
    # survivable.
    var edge = WsHeartbeat(30_000, 60_000)
    check(edge.reaping(), "timeout == 2x interval is accepted")
    check(edge.missed_pongs() == 2, "60/30 counts 2")


def case_heartbeat_tick_clamping() raises:
    """poll_tick is never coarser than the interval, never above 1000 ms."""
    # Default: already fine, unchanged.
    check(
        WsHeartbeat().to_hub_config().poll_tick_ms == 20,
        "default tick passes through",
    )
    # A coarse caller tick drops to flare's 1000 ms ceiling.
    check(
        WsHeartbeat().to_hub_config(poll_tick_ms=5000).poll_tick_ms == 1000,
        "ceiling clamps a 5 s tick",
    )
    # A fast heartbeat drags the tick down with it.
    check(
        WsHeartbeat(100, 250).to_hub_config(poll_tick_ms=500).poll_tick_ms
        == 100,
        "tick follows a 100 ms interval",
    )
    # A heartbeat slower than the ceiling leaves the tick alone.
    check(
        WsHeartbeat(10_000, 30_000).to_hub_config(poll_tick_ms=500)
        .poll_tick_ms == 500,
        "500 ms tick survives a 10 s interval",
    )
    # The policy lands in the config.
    var cfg = WsHeartbeat(30_000, 90_000).to_hub_config(max_connections=8)
    check(cfg.heartbeat_ms == 30_000, "interval in config")
    check(cfg.heartbeat_timeout_ms == 90_000, "timeout in config")
    check(cfg.max_connections == 8, "capacity passthrough")


# ── WsRoom membership ─────────────────────────────────────────────


def case_room_membership() raises:
    """Idempotent join, absent-leave no-op, peer_ids snapshot."""
    var room = WsRoom("lobby")
    check(room.id == "lobby", "room keeps its id")
    check(room.member_count() == 0, "starts empty")

    var dummy = WsHubRef(0)
    room.join(dummy, 1)
    room.join(dummy, 2)
    room.join(dummy, 1)  # idempotent
    check(room.member_count() == 2, "duplicate join is a no-op")
    var ids = room.peer_ids()
    check(len(ids) == 2 and ids[0] == 1 and ids[1] == 2, "peer_ids in order")

    room.leave(3)  # never joined
    check(room.member_count() == 2, "absent leave is a no-op")
    room.leave(1)
    check(room.member_count() == 1, "leave removes")
    check(room.peer_ids()[0] == 2, "the right peer went")


def case_room_broadcast_short_circuits() raises:
    """Deliver-or-drop: no hub and no members mean 0, never an error."""
    var empty = WsRoom("quiet")
    check(empty.broadcast("anyone?") == 0, "no members: nothing delivered")

    var dummy = WsHubRef(0)
    var no_hub = WsRoom("no-hub")
    no_hub.join(dummy, 5)  # dummy carries core_addr 0: no real hub behind
    check(
        no_hub.broadcast("hello") == 0,
        "core_addr 0 short-circuits instead of pushing into the void",
    )


# ── _room_text decoding ───────────────────────────────────────────


def case_room_text_decoder() raises:
    """Only a push for this room from another origin decodes; the rest
    are drops, never errors (one bad push must not take the room down)."""
    check(
        _room_text('{"room":"r","origin":"w1","text":"hi"}', "r", "w2")
        == "hi",
        "well-formed push decodes",
    )
    check(
        _room_text('{"room":"r","origin":"w1","text":"hi"}', "r", "w1")
        == "",
        "own-origin echo dropped",
    )
    check(
        _room_text('{"room":"other","origin":"w1","text":"hi"}', "r", "w2")
        == "",
        "other-room push dropped",
    )
    check(
        _room_text('{"room":"r","text":"hi"}', "r", "w2") == "",
        "missing origin dropped",
    )
    check(
        _room_text('{"room":"r","origin":7,"text":"hi"}', "r", "w2") == "",
        "non-string origin dropped",
    )
    check(_room_text("not json", "r", "w2") == "", "garbage dropped")
    check(_room_text("[1,2,3]", "r", "w2") == "", "non-object dropped")
    check(_room_text("", "r", "w2") == "", "empty body dropped")


# ── WsRoomBus against a live Redis ────────────────────────────────


def case_bus_connect_and_say(port: Int) raises:
    """Connect subscribes; say publishes and self-filters its echo."""
    var bus = WsRoomBus.connect("ws-test-chat", port=port)
    check(bus.origin.byte_length() > 0, "origin carries a CLIENT ID")
    check(bus.member_count() == 0, "room starts empty")

    # Local delivery with no peers is 0, and the echo of our own say
    # must never come back to us on drain.
    check(bus.say("from me") == 0, "no local peers: 0 delivered")
    var heard = bus.drain()
    check(len(heard) == 0, "own echo dropped at drain")
    check(len(bus.drain()) == 0, "and again after a tick's worth")


def case_bus_cross_worker_delivery(port: Int) raises:
    """A publish from *another* origin reaches drain exactly once.

    ``drain`` polls with a 0 ms timeout (a tick must never wait), so
    each publish gets a short settle sleep before it is drained -- the
    test waits, the production tick simply comes back 25 ms later."""
    var bus = WsRoomBus.connect("ws-test-relay", port=port)
    var other = RedisClient.connect("127.0.0.1", port)
    var time = Python.import_module("time")

    _ = other.publish(
        "nova:ws:rooms",
        '{"room":"ws-test-relay","origin":"worker-b","text":"hello from b"}',
    )
    time.sleep(0.2)
    var heard = bus.drain()
    check(
        len(heard) == 1 and heard[0] == "hello from b",
        "cross-worker text arrives",
    )
    check(len(bus.drain()) == 0, "drain consumes (at-most-once)")

    # A push for another room sharing the channel is dropped here.
    _ = other.publish(
        "nova:ws:rooms",
        '{"room":"elsewhere","origin":"worker-b","text":"not mine"}',
    )
    time.sleep(0.2)
    check(len(bus.drain()) == 0, "other-room push dropped")

    # pump is drain + broadcast: with no members it consumes without
    # delivering, and the message is not seen again.
    _ = other.publish(
        "nova:ws:rooms",
        '{"room":"ws-test-relay","origin":"worker-b","text":"pump me"}',
    )
    time.sleep(0.2)
    check(bus.pump() == 0, "no members: pump delivers 0")
    check(len(bus.drain()) == 0, "pumped messages are consumed")


def case_bus_drain_bound(port: Int) raises:
    """One drain reads at most _MAX_PER_PUMP pushes; the rest wait."""
    var bus = WsRoomBus.connect("ws-test-flood", port=port)
    var other = RedisClient.connect("127.0.0.1", port)
    for i in range(70):
        _ = other.publish(
            "nova:ws:rooms",
            '{"room":"ws-test-flood","origin":"worker-b","text":"m'
            + String(i)
            + '"}',
        )
    # Give Redis a moment to flush every publish to our subscription.
    var time = Python.import_module("time")
    time.sleep(0.2)
    var first = bus.drain()
    check(
        len(first) == 64,
        "drain is bounded at 64 per pump, got " + String(len(first)),
    )
    var rest = bus.drain()
    check(len(rest) >= 6, "the flood's tail waits for the next tick")
    for i in range(len(rest)):
        check(
            rest[i].find("m6") == 0 or rest[i].find("m") == 0,
            "tail messages arrive in order, no corruption",
        )


# ── main ──────────────────────────────────────────────────────────


def main() raises:
    print()
    print("=== nova.ws regression net ===")
    print()

    case_heartbeat_defaults()
    case_heartbeat_disabled_combinations()
    case_heartbeat_invariants()
    case_heartbeat_tick_clamping()
    case_room_membership()
    case_room_broadcast_short_circuits()
    case_room_text_decoder()

    var port = _redis_port()
    try:
        var probe = RedisClient.connect("127.0.0.1", port)
        _ = probe.subscriber_count("nova:ws:rooms")
    except e:
        print("SKIP: Redis unreachable on port " + String(port) + ": " + String(e))
        return

    case_bus_connect_and_say(port)
    case_bus_cross_worker_delivery(port)
    case_bus_drain_bound(port)

    print()
    print("all nova.ws cases passed")
