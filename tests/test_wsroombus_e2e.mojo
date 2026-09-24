"""WS room bus, end to end across two real worker processes (segment 111).

Segment 110 pins the *decoding* of another worker's push by forging it
into a socketpair: no redis, no hub, no second process. This one runs the
thing the documentation actually promises — two worker processes, each
with its own hub and its own ``WsRoomBus`` (two redis connections each),
speaking to a real redis-server, driven by real ``WsClient`` peers.

What it asserts that 110 cannot:

- a peer on worker B hears a peer on worker A while B's room is doing
  nothing at all: nothing on B produces a callback of its own, so the
  text can only have arrived through ``on_tick`` → ``pump()``. That is
  the whole reason flare needed an ``on_tick`` in the first place.
- it hears it **once**. Redis echoes every publish back to its sender and
  ``say()`` has already delivered locally, so a missing origin filter
  shows up here as every message arriving twice. Caught by sending a
  second, different text and checking what B's *next* frame is: with the
  filter removed, that next frame is a repeat of the first.
- ``MEMBERCOUNT`` answers 1 on each side, not 2. The two peers really do
  sit in different processes, so a green run is evidence the text crossed
  a process boundary rather than staying inside one room.

Needs a redis-server on ``$NOVA_REDIS_PORT`` (default 6399);
``run_tests.sh`` starts a throwaway one for this segment, the way it does
for section 109.
"""

from std.os import getenv

from flare.net import SocketAddr
from flare.utils.posix_proc import SIGTERM, exit, fork, kill, usleep, waitpid
from flare.ws import WsClient, WsFrame, WsOpcode

from nova.ws import WsHub, WsHubConfig, WsHubHandler, WsHubRef, WsRoomBus


comptime _ROOM = "e2e-lobby"


def _redis_port() raises -> Int:
    return Int(py=getenv("NOVA_REDIS_PORT", "6399"))


# ── server side: one worker ───────────────────────────────────────────────────


struct BusServer(WsHubHandler):
    """Join every peer to the room, relay TEXT through the bus, pump on
    every tick. ``MEMBERCOUNT`` echoes this worker's own member count."""

    var bus: WsRoomBus

    def __init__(out self, var bus: WsRoomBus):
        self.bus = bus^

    def on_open(mut self, hub: WsHubRef, peer_id: Int) raises -> None:
        self.bus.join(hub, peer_id)

    def on_message(
        mut self, hub: WsHubRef, peer_id: Int, frame: WsFrame
    ) raises -> None:
        if frame.opcode != WsOpcode.TEXT:
            return
        var text = frame.text_payload()
        if text == "MEMBERCOUNT":
            _ = hub.send_text(
                peer_id, "count=" + String(self.bus.member_count())
            )
        else:
            _ = self.bus.say(text)

    def on_close(mut self, hub: WsHubRef, peer_id: Int) raises -> None:
        self.bus.leave(peer_id)

    def on_tick(mut self, hub: WsHubRef) raises -> None:
        _ = self.bus.pump()


def _serve_worker(var srv: WsHub, port: Int) raises:
    """Child process: serve one hub with one bus until the parent kills us.

    The bus is built **after** the fork, on purpose: it owns two redis
    sockets, and a socket shared with the parent would make both workers
    look like one publisher to ``CLIENT ID`` — the origin filter would
    then drop their own messages on both sides and nothing would cross.
    """
    var bus = WsRoomBus.connect(_ROOM, port=port)
    var handler = BusServer(bus^)
    var cfg = WsHubConfig(
        max_connections=16,
        queue_cap=16 * 1024,
        poll_tick_ms=5,
        handler_tick_ms=25,
    )
    try:
        srv.serve_hub(handler^, cfg)
    except e:
        print("[bus-child] serve_hub error: " + String(e))
    exit(0)


# ── helpers ───────────────────────────────────────────────────────────────────


def _expect_text(frame: WsFrame, want: String, ctx: String) raises:
    if frame.opcode != WsOpcode.TEXT:
        raise Error(ctx + ": opcode " + String(frame.opcode) + ", want TEXT")
    if frame.text_payload() != want:
        raise Error(
            ctx + ": payload '" + frame.text_payload() + "', want '" + want + "'"
        )


# ── the test ──────────────────────────────────────────────────────────────────


def test_fanout_across_two_workers() raises:
    """Two workers, one peer each: what one says the other hears — once,
    and without either of them having a callback to hang it on."""
    var port = _redis_port()
    # Probe from the parent first: with no redis this fails here, instead
    # of hanging on a recv() that waits for a push nobody can publish.
    _ = WsRoomBus.connect("e2e-probe", port=port)

    var srv_a = WsHub.bind(SocketAddr.localhost(0))
    var port_a = srv_a.local_addr().port  # read before the fork
    var srv_b = WsHub.bind(SocketAddr.localhost(0))
    var port_b = srv_b.local_addr().port

    var pid_a = fork()
    if pid_a == 0:
        _serve_worker(srv_a^, port)
    var pid_b = fork()
    if pid_b == 0:
        _serve_worker(srv_b^, port)

    try:
        usleep(600_000)
        var c1 = WsClient.connect("ws://127.0.0.1:" + String(port_a))
        var c2 = WsClient.connect("ws://127.0.0.1:" + String(port_b))
        usleep(300_000)

        # Each worker sees only its own peer — the room is per-process,
        # which is what makes the next two assertions worth anything.
        c1.send_text("MEMBERCOUNT")
        _expect_text(c1.recv(), "count=1", "worker A member count")
        c2.send_text("MEMBERCOUNT")
        _expect_text(c2.recv(), "count=1", "worker B member count")

        # A speaks. B's room is idle: no join, no message, no close —
        # nothing but the tick can be carrying this.
        c1.send_text("from-a")
        _expect_text(c1.recv(), "from-a", "A hears itself locally")
        _expect_text(c2.recv(), "from-a", "B hears A across processes")

        # ...exactly once. A second, different text is what B must hear
        # next; without the origin filter this frame is "from-a" again.
        c1.send_text("second-a")
        _expect_text(c1.recv(), "second-a", "A hears its second text")
        _expect_text(c2.recv(), "second-a", "B hears A's second text (no dupe)")

        # And the other way round, because the bus is symmetric.
        c2.send_text("from-b")
        _expect_text(c2.recv(), "from-b", "B hears itself locally")
        _expect_text(c1.recv(), "from-b", "A hears B across processes")

        c1.close()
        c2.close()
    except e:
        _ = kill(pid_a, SIGTERM)
        _ = kill(pid_b, SIGTERM)
        waitpid(pid_a)
        waitpid(pid_b)
        raise Error("cross-worker fan-out FAILED: " + String(e))
    _ = kill(pid_a, SIGTERM)
    _ = kill(pid_b, SIGTERM)
    waitpid(pid_a)
    waitpid(pid_b)


def main() raises:
    var passed = 0
    var total = 1

    try:
        test_fanout_across_two_workers()
        passed += 1
        print("[PASS] cross-worker fan-out (idle room, no duplication)")
    except e:
        print("[FAIL] cross-worker fan-out — " + String(e))

    print("")
    print("ws room bus e2e: " + String(passed) + "/" + String(total) + " passed")
    if passed < total:
        raise Error("some ws room bus e2e tests FAILED")
