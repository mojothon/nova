"""Server-side WebSocket heartbeat tests (nova.ws.WsHeartbeat + flare hub).

Why these exist
---------------
A WebSocket peer that dies ugly leaves nothing behind but a socket the
kernel will time out eventually — hours later, by default. Until then the
hub still counts it in every room it joined. Server-driven PING plus a
silence deadline is the fix, and this file is what keeps it honest:

- policy defaults / invariants / off / to-hub-config: pure arithmetic
  and validation, no sockets.
- dead peer is reaped: a peer that never answers its PINGs is closed
  *and pruned from the room* — server-side proof that this is not merely
  "we sent a PING".
- live peer survives the deadline: a peer that answers stays past several
  deadlines. Without it, the previous test would also pass if the hub
  simply closed everybody on a timer.

Both end-to-end tests fork a real hub (no mocking of the transport: the
thing under test is a timing behaviour of real sockets).
"""

from std.collections import List

from flare.net import SocketAddr
from flare.utils.posix_proc import SIGTERM, exit, fork, kill, usleep, waitpid
from flare.ws import WsClient, WsFrame, WsOpcode

from nova.ws import (
    DEFAULT_HEARTBEAT_MS,
    DEFAULT_HEARTBEAT_TIMEOUT_MS,
    DEFAULT_HEARTBEAT_TICK_MS,
    WsHeartbeat,
    WsHub,
    WsHubConfig,
    WsHubHandler,
    WsHubRef,
    WsRoom,
)


# ── timing shared by the fork tests ───────────────────────────────────────────
# Short enough for a test suite, still separated by the same 1:4 ratio the
# production defaults use (reaping survives several missed PONGs). The
# poll tick must not exceed the interval — see test_policy_to_hub_config.
comptime TEST_HEARTBEAT_MS = 150
comptime TEST_TIMEOUT_MS = 600
comptime TEST_TICK_MS = 20


# ── server-side handler ───────────────────────────────────────────────────────


struct HeartbeatServer(WsHubHandler):
    """Join every peer to a room; echo TEXT back to its sender."""

    var room: WsRoom

    def __init__(out self, var room: WsRoom):
        self.room = room^

    def on_open(mut self, hub: WsHubRef, peer_id: Int) raises -> None:
        self.room.join(hub, peer_id)

    def on_message(
        mut self, hub: WsHubRef, peer_id: Int, frame: WsFrame
    ) raises -> None:
        if frame.opcode != WsOpcode.TEXT:
            return
        var text = frame.text_payload()
        if text == "MEMBERCOUNT":
            _ = hub.send_text(
                peer_id, "count=" + String(self.room.member_count())
            )
        else:
            # Echo to the sender only. A broadcast would leave queued
            # frames in every observer's buffer and make "did the room
            # change?" reads ambiguous.
            _ = hub.send_text(peer_id, text)

    def on_close(mut self, hub: WsHubRef, peer_id: Int) raises -> None:
        self.room.leave(peer_id)


struct ForkedHub(Copyable, Movable):
    """A forked hub server child plus the port its parent can reach."""

    var pid: Int
    var port: Int

    def __init__(out self, pid: Int, port: Int):
        self.pid = pid
        self.port = port

    def url(self) raises -> String:
        return "ws://127.0.0.1:" + String(self.port)

    def stop(mut self):
        _ = kill(self.pid, SIGTERM)
        waitpid(self.pid)


def _child_cfg() raises -> WsHubConfig:
    """Hub config the forked server child serves with."""
    return WsHeartbeat(
        interval_ms=TEST_HEARTBEAT_MS, timeout_ms=TEST_TIMEOUT_MS
    ).to_hub_config(
        max_connections=16, queue_cap=16 * 1024, poll_tick_ms=TEST_TICK_MS
    )


def _spawn_server() raises -> ForkedHub:
    """Bind a hub, fork the server child, wait for its accept loop."""
    var srv = WsHub.bind(SocketAddr.localhost(0))
    var port = srv.local_addr().port  # read before fork
    var pid = fork()
    if pid == 0:
        var handler = HeartbeatServer(WsRoom("hb-lobby"))
        try:
            srv.serve_hub(handler^, _child_cfg())
        except e:
            print("[hb-child] serve_hub error: " + String(e))
        exit(0)
    usleep(400_000)  # let the child reach its accept loop
    return ForkedHub(pid, Int(port))


# ── policy tests (no network) ─────────────────────────────────────────────────


def test_policy_defaults() raises:
    """Out of the box: 30 s PING, 90 s deadline, three missed PONGs."""
    var hb = WsHeartbeat()
    if hb.interval_ms != DEFAULT_HEARTBEAT_MS:
        raise Error(
            "defaults: interval want "
            + String(DEFAULT_HEARTBEAT_MS)
            + ", got "
            + String(hb.interval_ms)
        )
    if hb.timeout_ms != DEFAULT_HEARTBEAT_TIMEOUT_MS:
        raise Error(
            "defaults: timeout want "
            + String(DEFAULT_HEARTBEAT_TIMEOUT_MS)
            + ", got "
            + String(hb.timeout_ms)
        )
    if hb.missed_pongs() != 3:
        raise Error(
            "defaults: missed_pongs want 3, got " + String(hb.missed_pongs())
        )
    if not (hb.enabled() and hb.reaping()):
        raise Error("defaults: policy should both ping and reap")


def test_policy_invariants() raises:
    """The two knobs may not contradict each other — with reasons."""
    var cases = List[String]()
    cases.append("timeout without interval")
    cases.append("deadline shorter than two intervals")
    cases.append("negative interval")
    cases.append("negative timeout")
    for what in cases:
        var raised = False
        try:
            if what == "timeout without interval":
                _ = WsHeartbeat(interval_ms=0, timeout_ms=1000)
            elif what == "deadline shorter than two intervals":
                _ = WsHeartbeat(interval_ms=10_000, timeout_ms=15_000)
            elif what == "negative interval":
                _ = WsHeartbeat(interval_ms=-1)
            else:
                _ = WsHeartbeat(interval_ms=1000, timeout_ms=-5)
        except:
            raised = True
        if not raised:
            raise Error(
                "invariants: " + what + " was accepted, want a rejection"
            )

    # The boundary itself is legal: exactly two missed PONGs.
    var edge = WsHeartbeat(interval_ms=10_000, timeout_ms=20_000)
    if edge.missed_pongs() < 2:
        raise Error(
            "invariants: timeout == 2 * interval must survive two misses"
        )


def test_policy_off() raises:
    """0/0 means "no heartbeat" end to end, not merely no reaping."""
    var hb = WsHeartbeat(interval_ms=0, timeout_ms=0)
    if hb.enabled() or hb.reaping():
        raise Error("off: nothing should be enabled")
    if hb.missed_pongs() != 0:
        raise Error("off: missed_pongs must be 0 with nothing to count")
    var cfg = hb.to_hub_config()
    if cfg.heartbeat_ms != 0 or cfg.heartbeat_timeout_ms != 0:
        raise Error("off: hub config carries heartbeat values")
    if cfg.poll_tick_ms != DEFAULT_HEARTBEAT_TICK_MS:
        raise Error(
            "off: the poll tick stays at the default (clamping it to a"
            " zero interval would busy-loop the hub), got "
            + String(cfg.poll_tick_ms)
        )


def test_policy_to_hub_config() raises:
    """The emitted config follows the policy, and its poll tick can never
    hide a deadline behind a coarser clock."""
    var hb = WsHeartbeat(interval_ms=10_000, timeout_ms=40_000)
    var cfg = hb.to_hub_config(max_connections=8, queue_cap=512)
    if cfg.heartbeat_ms != 10_000:
        raise Error("hub config: heartbeat_ms did not follow the policy")
    if cfg.heartbeat_timeout_ms != 40_000:
        raise Error("hub config: heartbeat_timeout_ms did not follow")
    if cfg.max_connections != 8 or cfg.queue_cap != 512:
        raise Error("hub config: sizing arguments were dropped")

    # A tick slower than the interval would make every deadline late.
    var short_ping = WsHeartbeat(interval_ms=100, timeout_ms=400)
    var clamped = short_ping.to_hub_config(poll_tick_ms=500)
    if clamped.poll_tick_ms != 100:
        raise Error(
            "hub config: poll tick want clamped to the 100 ms interval, got "
            + String(clamped.poll_tick_ms)
        )
    # ...but never coarser than flare's own 1000 ms ceiling, either.
    var clamped_ceiling = hb.to_hub_config(poll_tick_ms=60_000)
    if clamped_ceiling.poll_tick_ms != 1000:
        raise Error(
            "hub config: poll tick want 1000 (flare ceiling), got "
            + String(clamped_ceiling.poll_tick_ms)
        )
    # A legal tick is left alone.
    var kept = hb.to_hub_config(poll_tick_ms=5)
    if kept.poll_tick_ms != 5:
        raise Error("hub config: a legal poll tick was modified")


# ── end-to-end tests (fork-and-serve) ─────────────────────────────────────────


def test_dead_peer_is_reaped() raises:
    """A peer that answers nothing is closed and leaves the room, while a
    healthy peer on the same hub is untouched."""
    var hub0 = _spawn_server()
    var url = hub0.url()
    try:
        # c_quiet never reads: every PING goes unanswered. c_probe is the
        # observer — it asks the server what the room looks like.
        var c_quiet = WsClient.connect(url)
        var c_probe = WsClient.connect(url)
        usleep(80_000)

        c_probe.send_text("MEMBERCOUNT")
        var before = c_probe.recv()
        if before.text_payload() != "count=2":
            raise Error(
                "dead peer: room count before reap "
                + before.text_payload()
                + ", want count=2"
            )

        # Wait out the deadline — but keep *this* peer answering. An
        # observer that merely slept would be exactly as silent as the
        # peer under test and get reaped alongside it (that failure mode
        # shows up here as BrokenPipe on the next send).
        var waited_ms = 0
        var saw_prune = False
        while waited_ms < 4_000:
            c_probe.send_text("MEMBERCOUNT")
            var reply = c_probe.recv()
            if reply.text_payload() == "count=1":
                saw_prune = True
                break
            usleep(100_000)
            waited_ms += 100
        if not saw_prune:
            raise Error(
                "dead peer: room never dropped the silent member within "
                + String(waited_ms)
                + " ms"
            )

        # And the silent peer is gone from the wire too: either it reads
        # the server's CLOSE, or the socket is already dead — answering a
        # buffered PING on a closed connection is what raises here, and
        # "answering is impossible" is the same observation. The room
        # count above is the authoritative assertion; this is the
        # client-side echo of it.
        var saw_close = True
        try:
            var closing = c_quiet.recv()
            if closing.opcode != WsOpcode.CLOSE:
                saw_close = False
        except:
            # Answering a buffered PING on an already-closed connection
            # is what raises here: "impossible to answer" is the same
            # observation as "the server closed us".
            pass
        if not saw_close:
            raise Error("dead peer: connection survived the deadline")
        c_probe.close()
        c_quiet.close()
    except e:
        hub0.stop()
        raise Error("dead peer reap FAILED: " + String(e))
    hub0.stop()


def test_live_peer_survives_the_deadline() raises:
    """A peer that answers PINGs keeps its connection past several
    deadlines — otherwise the previous test would pass for both."""
    var hub0 = _spawn_server()
    var url = hub0.url()
    try:
        var c1 = WsClient.connect(url)
        var c2 = WsClient.connect(url)
        usleep(80_000)

        # ~1.2 s of round-tripping: eight PING intervals, two silence
        # deadlines' worth of time. recv() answers PINGs internally, so
        # each peer keeps earning its keep; both are exercised, so
        # neither is "alive" merely by never being asked.
        var rounds = 0
        var want_rounds = 8
        while rounds < want_rounds:
            var tag = "tick" + String(rounds)
            c1.send_text(tag + "-1")
            var got1 = c1.recv()
            c2.send_text(tag + "-2")
            var got2 = c2.recv()
            if got1.opcode != WsOpcode.TEXT or got2.opcode != WsOpcode.TEXT:
                raise Error(
                    "live peer: round "
                    + String(rounds)
                    + " got opcodes "
                    + String(got1.opcode)
                    + " / "
                    + String(got2.opcode)
                    + ", want TEXT"
                )
            if got1.text_payload() != tag + "-1":
                raise Error(
                    "live peer: round "
                    + String(rounds)
                    + " c1 echoed "
                    + got1.text_payload()
                )
            if got2.text_payload() != tag + "-2":
                raise Error(
                    "live peer: round "
                    + String(rounds)
                    + " c2 echoed "
                    + got2.text_payload()
                )
            rounds += 1
            usleep(150_000)

        # Both still in the room → nobody was reaped for being quiet.
        c2.send_text("MEMBERCOUNT")
        var count = c2.recv()
        if count.text_payload() != "count=2":
            raise Error(
                "live peer: after the deadline window the room is "
                + count.text_payload()
                + ", want count=2"
            )

        c1.close()
        c2.close()
    except e:
        hub0.stop()
        raise Error("live peer survival FAILED: " + String(e))
    hub0.stop()


def _spawn_pump_client(url: String) raises -> Int:
    """Fork a peer that answers PINGs and never sends a byte of its own.

    That is the interesting case for a heartbeat: a browser tab sitting
    idle is exactly this peer, and it must not be reaped for being
    quiet. It cannot be done in-process — ``recv()`` blocks until a data
    frame arrives, and this peer never gets one.
    """
    var pid = fork()
    if pid == 0:
        var c = WsClient.connect(url)
        while True:
            try:
                _ = c.recv()
            except:
                break
        exit(0)
    return pid


def test_pong_alone_keeps_peer_alive() raises:
    """A peer whose only traffic is PONG stays connected past the
    deadline: PONG is proof of life, not noise to be ignored."""
    var hub0 = _spawn_server()
    var url = hub0.url()
    var pump_pid = 0
    try:
        pump_pid = _spawn_pump_client(url)
        var me = WsClient.connect(url)
        usleep(250_000)  # let the pump peer finish its handshake

        # ~2 s: three deadlines' worth. The pump peer sends nothing but
        # PONGs; the room must stay at two members the whole time.
        var waited_ms = 0
        var stayed = True
        while waited_ms < 2_000:
            me.send_text("MEMBERCOUNT")
            var reply = me.recv()
            if reply.text_payload() != "count=2":
                stayed = False
                break
            usleep(100_000)
            waited_ms += 100
        if not stayed:
            raise Error(
                "pong-only peer: a peer that answered its PINGs was reaped"
                " (PONG is not refreshing the liveness clock)"
            )

        # Once it really goes, the room drops again — proof the peer was
        # actually connected and merely idle.
        _ = kill(pump_pid, SIGTERM)
        waitpid(pump_pid)
        pump_pid = 0
        var dropped = False
        var wait_drop_ms = 0
        while wait_drop_ms < 2_000:
            me.send_text("MEMBERCOUNT")
            var reply = me.recv()
            if reply.text_payload() == "count=1":
                dropped = True
                break
            usleep(100_000)
            wait_drop_ms += 100
        if not dropped:
            raise Error(
                "pong-only peer: after the peer died the room never dropped"
                " to one member"
            )

        me.close()
    except e:
        if pump_pid > 0:
            _ = kill(pump_pid, SIGTERM)
            waitpid(pump_pid)
        hub0.stop()
        raise Error("pong-only peer FAILED: " + String(e))
    hub0.stop()


# ── main dispatch ─────────────────────────────────────────────────────────────


def main() raises:
    var tests = List[String]()
    tests.append("policy defaults")
    tests.append("policy invariants")
    tests.append("policy off")
    tests.append("policy to hub config")
    tests.append("dead peer is reaped")
    tests.append("live peer survives the deadline")
    tests.append("pong alone keeps peer alive")

    var passed = 0
    var total = len(tests)
    for name in tests:
        try:
            if name == "policy defaults":
                test_policy_defaults()
            elif name == "policy invariants":
                test_policy_invariants()
            elif name == "policy off":
                test_policy_off()
            elif name == "policy to hub config":
                test_policy_to_hub_config()
            elif name == "dead peer is reaped":
                test_dead_peer_is_reaped()
            elif name == "live peer survives the deadline":
                test_live_peer_survives_the_deadline()
            elif name == "pong alone keeps peer alive":
                test_pong_alone_keeps_peer_alive()
            passed += 1
            print("[PASS] " + name)
        except e:
            print("[FAIL] " + name + " — " + String(e))

    print()
    print("Results:", String(passed), "/", String(total), "passed")
    if passed < total:
        raise Error("Some WS heartbeat tests failed")
