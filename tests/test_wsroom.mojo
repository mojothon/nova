"""WebSocket room tests — verify WsRoom lifecycle, membership tracking,
and message queue semantics.

``join()``/``leave()`` require a live ``WsConnection`` (no TCP stream in
unit tests), so they are exercised in integration scenarios.  The queue
semantics of ``drain()`` are covered here via the extracted pure function
``_pop_peer_messages``, which needs no connection.
"""

from std.python import Python, PythonObject

from nova.ws.room import (
    WsRoom,
    broadcast_to_room,
    _rooms_dict,
    _queues_dict,
    _room_members,
    _room_queue,
    _peer_key,
    _pop_peer_messages,
)
from flare.net import SocketAddr
from nova.testing.check import check


# ── helpers ──────────────────────────────────────────────────────────────────


def _add_test_member(room_id: String, peer: String) raises:
    var members = _room_members(room_id)
    var py_append = Python.evaluate("lambda lst, x: lst.append(x)")
    _ = py_append(members, PythonObject(peer))


def _seed_entry(room_id: String, peer: String, msg: String) raises:
    var queue = _room_queue(room_id)
    var py_append = Python.evaluate("lambda lst, x: lst.append(x)")
    _ = py_append(queue, Python.evaluate("lambda p, m: (p, m)")(
        PythonObject(peer), PythonObject(msg)))


def _queue_len(room_id: String) raises -> Int:
    var queue = _room_queue(room_id)
    return Int(py=Python.int(
        Python.evaluate("lambda lst: len(lst)")(queue)
    ))


def _clear_rooms() raises:
    var rooms = _rooms_dict()
    var py_clear = Python.evaluate("lambda d: d.clear()")
    _ = py_clear(rooms)
    var queues = _queues_dict()
    _ = py_clear(queues)


# ── tests ────────────────────────────────────────────────────────────────────


def test_create() raises:
    _clear_rooms()
    var room = WsRoom("lobby")
    check(room.id == "lobby", "id mismatch")


def test_member_count_empty() raises:
    _clear_rooms()
    var room = WsRoom("empty_room")
    check(room.member_count() == 0, "expected 0 members")


def test_members_empty() raises:
    _clear_rooms()
    var room = WsRoom("empty")
    var mlist = room.members()
    var n = Int(py=Python.int(
        Python.evaluate("lambda lst: len(lst)")(mlist)
    ))
    check(n == 0, "expected empty members list")


def test_member_count_with_members() raises:
    _clear_rooms()
    _add_test_member("room_a", "192.168.1.1:8080")
    _add_test_member("room_a", "10.0.0.2:9000")
    var room = WsRoom("room_a")
    check(room.member_count() == 2, "expected 2 members")


def test_members_with_members() raises:
    _clear_rooms()
    _add_test_member("room_b", "10.0.0.1:3000")
    var room = WsRoom("room_b")
    var mlist = room.members()
    var n = Int(py=Python.int(
        Python.evaluate("lambda lst: len(lst)")(mlist)
    ))
    check(n == 1, "expected 1 member")


def test_broadcast_empty_room() raises:
    _clear_rooms()
    var room = WsRoom("empty_bcast")
    room.broadcast("nobody here")
    check(_queue_len("empty_bcast") == 0, (
        "no queue entries expected for empty room"
    ))


def test_broadcast_enqueues() raises:
    _clear_rooms()
    _add_test_member("chat", "peer_a")
    _add_test_member("chat", "peer_b")
    var room = WsRoom("chat")
    room.broadcast("hello")
    # Each member gets one copy
    check(_queue_len("chat") == 2, (
        "expected 2 queue entries (1 per member)"
    ))


def test_broadcast_multiple() raises:
    _clear_rooms()
    _add_test_member("multi", "a")
    _add_test_member("multi", "b")
    var room = WsRoom("multi")
    room.broadcast("msg1")
    room.broadcast("msg2")
    room.broadcast("msg3")
    check(_queue_len("multi") == 6, "expected 6 entries (3 msgs * 2 members)")


def test_broadcast_queue_contains_peer_msg_pairs() raises:
    _clear_rooms()
    _add_test_member("pairs", "peer_x")
    var room = WsRoom("pairs")
    room.broadcast("test_msg")
    var queue = _room_queue("pairs")
    var entry = Python.evaluate("lambda lst: lst[0]")(queue)
    var peer = Python.evaluate("lambda t: t[0]")(entry)
    var msg = Python.evaluate("lambda t: t[1]")(entry)
    var py_str = Python.evaluate("lambda s: str(s)")
    check(String(py_str(peer)) == "peer_x", "peer key mismatch")
    check(String(py_str(msg)) == "test_msg", "message mismatch")


def test_peer_key() raises:
    var addr = SocketAddr.unspecified(8080)
    var key = _peer_key(addr)
    check(String(key).startswith("0.0.0.0:"), (
        "peer key should contain ip:port"
    ))


def test_broadcast_to_room_convenience() raises:
    _clear_rooms()
    _add_test_member("conv", "p1")
    _add_test_member("conv", "p2")
    broadcast_to_room("conv", "convenience_msg")
    check(_queue_len("conv") == 2, (
        "convenience function should enqueue messages"
    ))


def test_rooms_independent() raises:
    _clear_rooms()
    _add_test_member("room_1", "a")
    _add_test_member("room_2", "b")
    _add_test_member("room_2", "c")
    var r1 = WsRoom("room_1")
    var r2 = WsRoom("room_2")
    check(r1.member_count() == 1, "room_1 should have 1 member")
    check(r2.member_count() == 2, "room_2 should have 2 members")


def test_broadcast_one_room_not_affect_another() raises:
    _clear_rooms()
    _add_test_member("room_a", "x")
    _add_test_member("room_b", "y")
    var ra = WsRoom("room_a")
    ra.broadcast("for_a")
    check(_queue_len("room_a") == 1, "room_a queue")
    check(_queue_len("room_b") == 0, "room_b should be empty")


def test_drain_pops_own_messages() raises:
    _clear_rooms()
    _seed_entry("drain_a", "p1", "m1")
    _seed_entry("drain_a", "p2", "m2")
    _seed_entry("drain_a", "p1", "m3")
    var queue = _room_queue("drain_a")
    var msgs = _pop_peer_messages(queue, "p1")
    var py_len = Python.evaluate("lambda lst: len(lst)")
    var py_get = Python.evaluate("lambda lst, i: lst[i]")
    var py_str = Python.evaluate("lambda s: str(s)")
    # Delivery order is last-enqueued first → ['m3', 'm1']
    check(Int(py=Python.int(py_len(msgs))) == 2, "expected 2 own messages")
    check(String(py_str(py_get(msgs, PythonObject(0)))) == "m3", (
        "m3 delivered first"
    ))
    check(String(py_str(py_get(msgs, PythonObject(1)))) == "m1", (
        "m1 delivered second"
    ))
    # The other peer's entry must stay in the queue.
    check(Int(py=Python.int(py_len(queue))) == 1, "queue keeps other peer")
    var remaining = py_get(queue, PythonObject(0))
    check(String(py_str(Python.evaluate("lambda t: t[0]")(remaining))) == "p2", (
        "remaining entry belongs to p2"
    ))


def test_drain_empty_queue_safe() raises:
    _clear_rooms()
    var queue = _room_queue("empty_drain")
    var msgs = _pop_peer_messages(queue, "nobody")
    var py_len = Python.evaluate("lambda lst: len(lst)")
    check(Int(py=Python.int(py_len(msgs))) == 0, "empty queue yields nothing")
    check(Int(py=Python.int(py_len(queue))) == 0, "queue stays empty")


def test_drain_no_match_keeps_queue() raises:
    _clear_rooms()
    _seed_entry("drain_c", "p1", "m1")
    _seed_entry("drain_c", "p2", "m2")
    var queue = _room_queue("drain_c")
    var msgs = _pop_peer_messages(queue, "ghost")
    var py_len = Python.evaluate("lambda lst: len(lst)")
    check(Int(py=Python.int(py_len(msgs))) == 0, "no messages for ghost")
    check(Int(py=Python.int(py_len(queue))) == 2, "queue unchanged")


# ── runner ───────────────────────────────────────────────────────────────────


def main() raises:
    var passed = 0
    var tests = 16

    try:
        test_create()
        passed += 1
        print("[PASS] create")
    except e:
        print("[FAIL] create —", String(e))

    try:
        test_member_count_empty()
        passed += 1
        print("[PASS] member_count empty")
    except e:
        print("[FAIL] member_count empty —", String(e))

    try:
        test_members_empty()
        passed += 1
        print("[PASS] members empty")
    except e:
        print("[FAIL] members empty —", String(e))

    try:
        test_member_count_with_members()
        passed += 1
        print("[PASS] member_count with members")
    except e:
        print("[FAIL] member_count with members —", String(e))

    try:
        test_members_with_members()
        passed += 1
        print("[PASS] members with members")
    except e:
        print("[FAIL] members with members —", String(e))

    try:
        test_broadcast_empty_room()
        passed += 1
        print("[PASS] broadcast empty room")
    except e:
        print("[FAIL] broadcast empty room —", String(e))

    try:
        test_broadcast_enqueues()
        passed += 1
        print("[PASS] broadcast enqueues")
    except e:
        print("[FAIL] broadcast enqueues —", String(e))

    try:
        test_broadcast_multiple()
        passed += 1
        print("[PASS] broadcast multiple")
    except e:
        print("[FAIL] broadcast multiple —", String(e))

    try:
        test_broadcast_queue_contains_peer_msg_pairs()
        passed += 1
        print("[PASS] broadcast queue pairs")
    except e:
        print("[FAIL] broadcast queue pairs —", String(e))

    try:
        test_peer_key()
        passed += 1
        print("[PASS] peer_key")
    except e:
        print("[FAIL] peer_key —", String(e))

    try:
        test_broadcast_to_room_convenience()
        passed += 1
        print("[PASS] broadcast_to_room convenience")
    except e:
        print("[FAIL] broadcast_to_room convenience —", String(e))

    try:
        test_rooms_independent()
        passed += 1
        print("[PASS] rooms independent")
    except e:
        print("[FAIL] rooms independent —", String(e))

    try:
        test_broadcast_one_room_not_affect_another()
        passed += 1
        print("[PASS] broadcast isolation")
    except e:
        print("[FAIL] broadcast isolation —", String(e))

    try:
        test_drain_pops_own_messages()
        passed += 1
        print("[PASS] drain pops own messages")
    except e:
        print("[FAIL] drain pops own messages —", String(e))

    try:
        test_drain_empty_queue_safe()
        passed += 1
        print("[PASS] drain empty queue safe")
    except e:
        print("[FAIL] drain empty queue safe —", String(e))

    try:
        test_drain_no_match_keeps_queue()
        passed += 1
        print("[PASS] drain no-match keeps queue")
    except e:
        print("[FAIL] drain no-match keeps queue —", String(e))

    print()
    print("Results:", passed, "/", tests, "passed")
    if passed < tests:
        raise Error("Some tests failed")
