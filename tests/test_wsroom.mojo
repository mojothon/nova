"""WebSocket room tests — event-driven hub model (flare >= 0.2).

``nova.ws.WsRoom`` now sits on Flare's concurrent WebSocket hub:
membership is tracked by hub ``peer_id`` and broadcasts are pushed
through ``WsHubRef`` (no drain protocol).  These tests serve a real
``WsHub`` in a forked child and drive it with ``WsClient`` peers:

- test_logic_membership: join idempotence / leave / peer_ids /
  member_count, plus the no-hub broadcast fallback (returns 0).
- test_logic_isolation: rooms are independent registries; a broadcast
  on one room never touches another's members.
- test_fanout_push_and_count: two peers join; a message from one
  reaches the *silent* second peer without it sending anything (the
  push model — the old cooperative ``drain()`` constraint is gone).
  A ``MEMBERCOUNT`` control frame echoes live room size back.
- test_prune_and_churn: closing a peer auto-prunes it from the room
  (``on_close`` → ``leave``); a fresh peer can still join afterwards
  and the hub keeps serving (accept loop + registry survive churn).
"""

from std.collections import List

from flare.net import SocketAddr
from flare.utils.posix_proc import SIGTERM, exit, fork, kill, usleep, waitpid
from flare.ws import WsClient, WsFrame, WsOpcode

from nova.ws import WsRoom, WsHub, WsHubConfig, WsHubHandler, WsHubRef


# ── server-side room handler ──────────────────────────────────────────────────


struct RoomServer(WsHubHandler):
    """Join every peer to one room; relay TEXT frames to the room.

    ``MEMBERCOUNT`` is a control frame that echoes the room's current
    member count back to the sender — it lets the client assert on
    server-side join / leave state.
    """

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
            _ = self.room.broadcast(text)

    def on_close(mut self, hub: WsHubRef, peer_id: Int) raises -> None:
        self.room.leave(peer_id)


# ── helpers ───────────────────────────────────────────────────────────────────


def _expect_text(frame: WsFrame, want: String, ctx: String) raises:
    if frame.opcode != WsOpcode.TEXT:
        raise Error(ctx + ": opcode " + String(frame.opcode) + ", want TEXT")
    if frame.text_payload() != want:
        raise Error(
            ctx + ": payload '" + frame.text_payload() + "', want '" + want + "'"
        )


# ── logic tests (no network) ──────────────────────────────────────────────────


def test_logic_membership() raises:
    """Join is idempotent; leave is a no-op when absent; broadcasts
    without an attached hub return 0 deliveries."""
    var room = WsRoom("t_logic_membership")
    var hub0 = WsHubRef(0)  # unattached: attach is skipped
    room.join(hub0, 7)
    room.join(hub0, 7)
    room.join(hub0, 9)
    if room.member_count() != 2:
        raise Error("membership: want 2 members after dedupe, got "
            + String(room.member_count()))
    var ids = room.peer_ids()
    if len(ids) != 2:
        raise Error("membership: peer_ids want len 2, got " + String(len(ids)))
    if ids[0] != 7 or ids[1] != 9:
        raise Error("membership: peer_ids keep join order, got "
            + String(ids[0]) + "," + String(ids[1]))
    room.leave(9)
    room.leave(9)  # absent: no-op
    if room.member_count() != 1:
        raise Error("membership: want 1 member after leave, got "
            + String(room.member_count()))
    var rest = room.peer_ids()
    if rest[0] != 7:
        raise Error("membership: leave(9) removes 9, keeping [7], got "
            + String(rest[0]))
    var delivered = room.broadcast("nobody-home")
    if delivered != 0:
        raise Error("membership: no-hub broadcast want 0, got "
            + String(delivered))
    room.leave(7)


def test_logic_isolation() raises:
    """Two rooms are independent registries; broadcasting on one never
    leaks into the other's members."""
    var room_a = WsRoom("t_logic_iso_a")
    var room_b = WsRoom("t_logic_iso_b")
    var hub0 = WsHubRef(0)
    room_a.join(hub0, 1)
    room_a.join(hub0, 2)
    room_b.join(hub0, 3)
    if room_a.member_count() != 2 or room_b.member_count() != 1:
        raise Error("isolation: room_a/room_b counts mismatch")
    var iso_delivered = room_a.broadcast("only-a")  # no hub → 0
    if iso_delivered != 0:
        raise Error("isolation: unattached broadcast returned non-zero")
    if room_a.member_count() != 2 or room_b.member_count() != 1:
        raise Error("isolation: membership leaked across rooms")
    room_a.leave(1)
    room_a.leave(2)
    room_b.leave(3)


# ── end-to-end tests (fork-and-serve) ─────────────────────────────────────────


def test_fanout_push_and_count() raises:
    """Two live peers; a message from one is pushed to the silent other
    (no drain needed), and MEMBERCOUNT echoes the live room size."""
    var srv = WsHub.bind(SocketAddr.localhost(0))
    var port = srv.local_addr().port  # read before fork
    var pid = fork()
    if pid == 0:
        # Child: serve the room hub until the parent kills us.
        var handler = RoomServer(WsRoom("lobby"))
        var cfg = WsHubConfig(
            max_connections=16, queue_cap=16 * 1024, poll_tick_ms=5
        )
        try:
            srv.serve_hub(handler^, cfg)
        except e:
            print("[room-child] serve_hub error: " + String(e))
        exit(0)

    var url = "ws://127.0.0.1:" + String(port)
    try:
        usleep(400_000)
        var c1 = WsClient.connect(url)
        var c2 = WsClient.connect(url)
        usleep(80_000)

        # Both peers are in the room (server-side count echo).
        c1.send_text("MEMBERCOUNT")
        _expect_text(c1.recv(), "count=2", "two peers joined")

        # c1 broadcasts; the *silent* c2 receives the push without
        # having sent anything (old model required drain()).
        c1.send_text("hello-push")
        _expect_text(c1.recv(), "hello-push", "c1 echo")
        _expect_text(c2.recv(), "hello-push", "c2 silent push")

        c1.close()
        c2.close()
    except e:
        _ = kill(pid, SIGTERM)
        waitpid(pid)
        raise Error("fanout push FAILED: " + String(e))
    _ = kill(pid, SIGTERM)
    waitpid(pid)


def test_prune_and_churn() raises:
    """Closing a peer auto-prunes it (on_close → leave); the hub and the
    room survive the churn for a fresh peer."""
    var srv = WsHub.bind(SocketAddr.localhost(0))
    var port = srv.local_addr().port
    var pid = fork()
    if pid == 0:
        # Child: serve the room hub until the parent kills us.
        var handler = RoomServer(WsRoom("lobby"))
        var cfg = WsHubConfig(
            max_connections=16, queue_cap=16 * 1024, poll_tick_ms=5
        )
        try:
            srv.serve_hub(handler^, cfg)
        except e:
            print("[room-child] serve_hub error: " + String(e))
        exit(0)

    var url = "ws://127.0.0.1:" + String(port)
    try:
        usleep(400_000)
        var c1 = WsClient.connect(url)
        var c2 = WsClient.connect(url)
        usleep(80_000)

        c1.send_text("MEMBERCOUNT")
        _expect_text(c1.recv(), "count=2", "two peers before prune")

        # Disconnect c2: on_close runs → leave → member count drops.
        c2.close()
        usleep(250_000)
        c1.send_text("MEMBERCOUNT")
        _expect_text(c1.recv(), "count=1", "peer pruned on close")

        # Broadcast now reaches only c1.
        c1.send_text("only-one")
        _expect_text(c1.recv(), "only-one", "single-member fanout")

        # A fresh peer reconnects: accept loop + registry survived.
        var c3 = WsClient.connect(url)
        usleep(80_000)
        c1.send_text("MEMBERCOUNT")
        _expect_text(c1.recv(), "count=2", "reconnected peer re-joins")

        c3.send_text("again")
        _expect_text(c3.recv(), "again", "c3 echo after churn")
        _expect_text(c1.recv(), "again", "c1 fanout after churn")

        c1.close()
        c3.close()
    except e:
        _ = kill(pid, SIGTERM)
        waitpid(pid)
        raise Error("prune/churn FAILED: " + String(e))
    _ = kill(pid, SIGTERM)
    waitpid(pid)


# ── main dispatch ─────────────────────────────────────────────────────────────


def main() raises:
    var tests = List[String]()
    tests.append("logic membership")
    tests.append("logic isolation")
    tests.append("fanout push + count")
    tests.append("prune + churn")

    var passed = 0
    var total = len(tests)
    for name in tests:
        try:
            if name == "logic membership":
                test_logic_membership()
            elif name == "logic isolation":
                test_logic_isolation()
            elif name == "fanout push + count":
                test_fanout_push_and_count()
            elif name == "prune + churn":
                test_prune_and_churn()
            passed += 1
            print("[PASS] " + name)
        except e:
            print("[FAIL] " + name + " — " + String(e))

    print()
    print("Results:", String(passed), "/", String(total), "passed")
    if passed < total:
        raise Error("Some WS room tests failed")
