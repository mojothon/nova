"""Tests for ``nova.events.CrossProcessBus`` — UDP-multicast fan-out bus."""

from std.collections import List
from std.python import Python, PythonObject

from nova.events import CrossProcessBus


# ── Helpers ───────────────────────────────────────────────────────────────


def _sleep_ms(ms: Float64) raises:
    var time = Python.import_module("time")
    _ = Python.evaluate(
        "lambda t, s: t.sleep(s / 1000.0)"
    )(time, PythonObject(ms))


def _py_len(x: PythonObject) raises -> Int:
    return Int(py=Python.evaluate("lambda x: len(x)")(x))


def _py_get(d: PythonObject, key: String) raises -> PythonObject:
    return Python.evaluate("lambda d, k: d[k]")(d, PythonObject(key))


def _make_recorder() raises -> PythonObject:
    """Return [recorder_list, handler]; handler appends [topic, payload]."""
    var rec = Python.list()
    var handler = Python.evaluate(
        "lambda rec: (lambda topic, payload: rec.append([topic, payload]))"
    )(rec)
    var pair = Python.list()
    _ = pair.append(rec)
    _ = pair.append(handler)
    return pair


def _make_throwing_handler() raises -> PythonObject:
    """Return a handler that always raises."""
    return Python.evaluate(
        "lambda: (lambda topic, payload: (_ for _ in ()).throw(RuntimeError('boom')))"
    )()


def assert_true(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


# ── Tests ─────────────────────────────────────────────────────────────────


def test_self_publish_delivers() raises:
    """`publish()` on a running bus delivers to local handlers (loopback)."""
    var bus = CrossProcessBus(port=47357)
    var pair = _make_recorder()
    var rec = pair[PythonObject(0)]
    var handler = pair[PythonObject(1)]
    bus.on("test.*", handler)
    bus.start()
    try:
        bus.publish("test.msg", Python.evaluate("lambda: {'a': 1}")())
        _sleep_ms(900.0)
        assert_true(_py_len(rec) == 1, "should have received 1 message")
        var topic = String(rec[PythonObject(0)][PythonObject(0)])
        assert_true(topic == "test.msg", "topic should round-trip")
        var payload = rec[PythonObject(0)][PythonObject(1)]
        var a = Int(py=_py_get(payload, "a"))
        assert_true(a == 1, "payload dict should round-trip via JSON")
    finally:
        bus.stop()


def test_wildcard_and_specific_matching() raises:
    """Glob patterns match; non-matching topics are dropped."""
    var bus = CrossProcessBus(port=47358)
    var a_pair = _make_recorder()
    var a_rec = a_pair[PythonObject(0)]
    var b_pair = _make_recorder()
    var b_rec = b_pair[PythonObject(0)]
    bus.on("a.*", a_pair[PythonObject(1)])
    bus.on("b.*", b_pair[PythonObject(1)])
    bus.start()
    try:
        bus.publish("a.created", PythonObject("x"))
        bus.publish("a.deleted", PythonObject("y"))
        bus.publish("b.created", PythonObject("z"))
        _sleep_ms(900.0)
        assert_true(_py_len(a_rec) == 2, "a.* should get 2 messages")
        assert_true(_py_len(b_rec) == 1, "b.* should get 1 message")
    finally:
        bus.stop()


def test_off_removes_handler() raises:
    """`off()` stops delivery to a handler."""
    var bus = CrossProcessBus(port=47359)
    var pair = _make_recorder()
    var rec = pair[PythonObject(0)]
    var handler = pair[PythonObject(1)]
    bus.on("e.*", handler)
    bus.off("e.*", handler)
    bus.start()
    try:
        bus.publish("e.x", PythonObject(1))
        _sleep_ms(700.0)
        assert_true(_py_len(rec) == 0, "unsubscribed handler should not fire")
    finally:
        bus.stop()


def test_off_keeps_sibling_handlers() raises:
    """`off()` removes *only* the handler it is given.

    Two handlers share one pattern, so they live in the same list and
    ``off`` has to rebuild it by identity.  ``test_off_removes_handler``
    cannot tell that apart from "removed everything": both leave the
    recorder empty.  This pins that identity discrimination actually
    happens — if every handler compared equal, both would drop out and
    the survivor here would stop firing.

    (Mutation-verified: forcing ``_py_addr`` to return a constant makes
    this fail while leaving the single-handler test green.)
    """
    var bus = CrossProcessBus(port=47363)
    var gone_pair = _make_recorder()
    var gone_rec = gone_pair[PythonObject(0)]
    var stay_pair = _make_recorder()
    var stay_rec = stay_pair[PythonObject(0)]
    bus.on("s.*", gone_pair[PythonObject(1)])
    bus.on("s.*", stay_pair[PythonObject(1)])
    bus.off("s.*", gone_pair[PythonObject(1)])
    bus.start()
    try:
        bus.publish("s.x", PythonObject("payload"))
        _sleep_ms(900.0)
        assert_true(
            _py_len(gone_rec) == 0, "removed handler should not fire"
        )
        assert_true(
            _py_len(stay_rec) == 1,
            "sibling handler must survive another handler's off()",
        )
    finally:
        bus.stop()


def test_two_buses_same_port_both_receive() raises:
    """Two buses on one port (two workers) both receive one publish."""
    var bus_a = CrossProcessBus(port=47360)
    var bus_b = CrossProcessBus(port=47360)
    var pair_a = _make_recorder()
    var pair_b = _make_recorder()
    bus_a.on("fan.*", pair_a[PythonObject(1)])
    bus_b.on("fan.*", pair_b[PythonObject(1)])
    bus_a.start()
    bus_b.start()
    try:
        bus_a.publish("fan.out", PythonObject("payload"))
        _sleep_ms(900.0)
        assert_true(
            _py_len(pair_a[PythonObject(0)]) == 1, "bus_a should receive"
        )
        assert_true(
            _py_len(pair_b[PythonObject(0)]) == 1, "bus_b should receive"
        )
    finally:
        bus_a.stop()
        bus_b.stop()


def test_handler_exception_isolated() raises:
    """A throwing handler does not prevent other handlers from firing."""
    var bus = CrossProcessBus(port=47361)
    var good_pair = _make_recorder()
    var good_rec = good_pair[PythonObject(0)]
    bus.on("iso.*", _make_throwing_handler())
    bus.on("iso.*", good_pair[PythonObject(1)])
    bus.start()
    try:
        bus.publish("iso.x", PythonObject("v"))
        _sleep_ms(900.0)
        assert_true(_py_len(good_rec) == 1, "healthy handler should still fire")
    finally:
        bus.stop()


def test_lifecycle_idempotent() raises:
    """`start`/`stop` are idempotent; is_running tracks state."""
    var bus = CrossProcessBus(port=47362)
    bus.start()
    bus.start()
    assert_true(bus.is_running(), "bus should be running after start")
    bus.stop()
    bus.stop()
    assert_true(not bus.is_running(), "bus should be stopped after stop")


# ── Test runner ───────────────────────────────────────────────────────────


def test_garbage_datagram_does_not_deafen_the_bus() raises:
    """A non-JSON datagram on the shared group must not kill the loop.

    224.0.0.251 is an admin-scoped group any process can write to; one
    malformed packet used to break the receive thread outright — the
    bus went silently deaf while ``is_running()`` still reported True.
    The garbage packet is skipped and the next real publish arrives.
    """
    var bus = CrossProcessBus(port=47363)
    var pair = _make_recorder()
    var rec = pair[PythonObject(0)]
    bus.on("g.*", pair[PythonObject(1)])
    bus.start()
    try:
        # Raw garbage from a sibling socket on the same group/port.
        var sock = Python.import_module("socket")
        var raw = Python.evaluate(
            "lambda: __import__('socket').socket("
            "__import__('socket').AF_INET, __import__('socket').SOCK_DGRAM)"
        )()
        _ = raw.setsockopt(
            sock.IPPROTO_IP, sock.IP_MULTICAST_IF, sock.inet_aton("127.0.0.1")
        )
        _ = raw.setsockopt(sock.IPPROTO_IP, sock.IP_MULTICAST_LOOP, 1)
        var dest = Python.evaluate("lambda p: ('224.0.0.251', p)")(
            PythonObject(47363)
        )
        _ = raw.sendto(Python.evaluate("lambda: b'not-json{{{'")(), dest)
        _sleep_ms(400.0)  # the garbage is processed and skipped
        bus.publish("g.after", PythonObject("alive"))
        _sleep_ms(900.0)
        assert_true(
            _py_len(rec) == 1,
            "the bus still delivers after a garbage datagram",
        )
        var topic = String(rec[PythonObject(0)][PythonObject(0)])
        assert_true(topic == "g.after", "the post-garbage topic arrives")
    finally:
        bus.stop()


def test_stop_really_stops_the_thread() raises:
    """``stop()`` must end the receive thread, not just clear the flag.

    The loop's 0.5 s poll timeout is what makes ``stop()`` possible: the
    thread wakes on the timeout, sees the cleared flag, exits.  A drift
    to a blocking ``recvfrom`` leaves the thread wedged forever — the
    flag is clear but the socket reader never lets go.
    """
    var bus = CrossProcessBus(port=47364)
    bus.start()
    var thread = bus._thread
    bus.stop()
    _sleep_ms(300.0)
    var alive = Bool(py=Python.int(thread.is_alive()))
    assert_true(
        not alive, "the receive thread is gone after stop(), not wedged"
    )


def main() raises:
    var tests = List[String]()
    tests.append("test_self_publish_delivers")
    tests.append("test_wildcard_and_specific_matching")
    tests.append("test_off_removes_handler")
    tests.append("test_off_keeps_sibling_handlers")
    tests.append("test_two_buses_same_port_both_receive")
    tests.append("test_handler_exception_isolated")
    tests.append("test_lifecycle_idempotent")
    tests.append("test_garbage_datagram_does_not_deafen_the_bus")
    tests.append("test_stop_really_stops_the_thread")

    var passed: Int = 0
    var failed: Int = 0

    for i in range(len(tests)):
        var name = tests[i]
        try:
            if name == "test_self_publish_delivers":
                test_self_publish_delivers()
            if name == "test_wildcard_and_specific_matching":
                test_wildcard_and_specific_matching()
            if name == "test_off_removes_handler":
                test_off_removes_handler()
            if name == "test_off_keeps_sibling_handlers":
                test_off_keeps_sibling_handlers()
            if name == "test_two_buses_same_port_both_receive":
                test_two_buses_same_port_both_receive()
            if name == "test_handler_exception_isolated":
                test_handler_exception_isolated()
            if name == "test_lifecycle_idempotent":
                test_lifecycle_idempotent()
            if name == "test_garbage_datagram_does_not_deafen_the_bus":
                test_garbage_datagram_does_not_deafen_the_bus()
            if name == "test_stop_really_stops_the_thread":
                test_stop_really_stops_the_thread()
            passed += 1
            var _out2 = Python.evaluate(
                "lambda s: __import__('sys').stdout.write(s)"
            )
            _ = _out2(PythonObject("  PASS: " + name + "\n"))
        except:
            failed += 1
            var _out2 = Python.evaluate(
                "lambda s: __import__('sys').stdout.write(s)"
            )
            _ = _out2(PythonObject("  FAIL: " + name + "\n"))

    var _out = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")
    var _py_str = Python.evaluate("lambda v: str(v)")
    var total = passed + failed
    _ = _out(PythonObject(
        "\nResults: " + String(_py_str(PythonObject(passed))) + "/"
        + String(_py_str(PythonObject(total))) + " passed\n"
    ))

    # Counted failures are worthless unless they reach the runner: every
    # segment is judged by this process's exit status (run_tests.sh sets
    # -o pipefail), so reporting "22/23" while exiting 0 keeps a red suite
    # green. Raise instead of silently returning.
    if failed > 0:
        raise Error(String(failed) + "/" + String(total) + " tests failed")
