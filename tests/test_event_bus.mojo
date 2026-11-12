"""Tests for ``nova.events`` — EventBus pub/sub."""

from std.collections import List
from std.python import Python, PythonObject

from nova.events.types import (
    EventBus,
    _glob_match,
)


# ── Test helpers ────────────────────────────────────────────────────────


def assert_true(cond: Bool, msg: String) raises:
    if not cond:
        var err = "FAIL: " + msg
        raise Error(err)


def assert_false(cond: Bool, msg: String) raises:
    if cond:
        var err = "FAIL: " + msg
        raise Error(err)


# ── EventBus ────────────────────────────────────────────────────────────


def test_bus_create() raises:
    """EventBus can be created."""
    var bus = EventBus()
    var count = bus.handler_count()
    assert_true(count == 0, "new bus should have 0 handlers")


def test_bus_on() raises:
    """On() registers a handler."""
    var bus = EventBus()
    var _noop = Python.evaluate("lambda: lambda e,d: None")()
    bus.on("user.created", _noop)
    var count = bus.handler_count()
    assert_true(count == 1, "should have 1 handler after on()")


def test_bus_emit_exact_match() raises:
    """Emit delivers to exact-match handlers."""
    var bus = EventBus()
    var results = Python.list()

    var _make_handler = Python.evaluate(
        "lambda results: lambda e,d: results.append(d)"
    )
    bus.on("user.created", _make_handler(results))
    bus.emit("user.created", PythonObject("data_1"))

    var _py_len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=_py_len(results))
    assert_true(n == 1, "handler should be called")


def test_bus_emit_no_match() raises:
    """Emit with no matching handlers is a no-op."""
    var bus = EventBus()
    var results = Python.list()
    var _make_handler = Python.evaluate(
        "lambda results: lambda e,d: results.append(1)"
    )
    bus.on("user.created", _make_handler(results))
    bus.emit("order.paid", PythonObject("ignored"))

    var _py_len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=_py_len(results))
    assert_true(n == 0, "no handler should match order.paid")


def test_bus_emit_wildcard_match() raises:
    """Wildcard patterns match events."""
    var bus = EventBus()
    var results = Python.list()

    var _make_handler = Python.evaluate(
        "lambda results: lambda e,d: results.append(e + ':' + str(d))"
    )
    bus.on("user.*", _make_handler(results))
    bus.emit("user.created", PythonObject("alice"))
    bus.emit("user.deleted", PythonObject("bob"))

    var _py_len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=_py_len(results))
    assert_true(n == 2, "wildcard should match both events")


def test_bus_emit_multiple_handlers() raises:
    """Multiple handlers for the same event all fire."""
    var bus = EventBus()
    var results = Python.list()

    var _make_handler = Python.evaluate(
        "lambda results, tag: lambda e,d: results.append(tag)"
    )
    bus.on("task.done", _make_handler(results, PythonObject("h1")))
    bus.on("task.done", _make_handler(results, PythonObject("h2")))
    bus.on("task.done", _make_handler(results, PythonObject("h3")))

    bus.emit("task.done", PythonObject("x"))

    var _py_len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=_py_len(results))
    assert_true(n == 3, "all 3 handlers should fire")


def test_bus_off() raises:
    """Off() removes a handler."""
    var bus = EventBus()
    var results = Python.list()
    var _make_handler = Python.evaluate(
        "lambda results: lambda e,d: results.append(1)"
    )
    var h = _make_handler(results)
    bus.on("test.event", h)
    assert_true(bus.handler_count() == 1, "should have 1 handler")

    bus.off("test.event", h)
    assert_true(bus.handler_count() == 0, "should have 0 after off")

    bus.emit("test.event", PythonObject("x"))
    var _py_len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=_py_len(results))
    assert_true(n == 0, "removed handler should not fire")


def test_bus_off_nonexistent() raises:
    """Off() on non-existent handler is a no-op."""
    var bus = EventBus()
    var _noop = Python.evaluate("lambda: lambda e,d: None")()
    bus.off("no.such", _noop)  # Should not raise
    assert_true(bus.handler_count() == 0, "should remain empty")


def test_bus_emit_handler_error_isolated() raises:
    """A failing handler does not block other handlers."""
    var bus = EventBus()
    var results = Python.list()

    var _failing = Python.evaluate(
        "lambda: lambda e,d: (_ for _ in ()).throw(Exception('boom'))"
    )()
    var _ok = Python.evaluate(
        "lambda results: lambda e,d: results.append('ok')"
    )(results)

    bus.on("event.x", _failing)
    bus.on("event.x", _ok)

    bus.emit("event.x", PythonObject("d"))

    var _py_len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=_py_len(results))
    assert_true(n == 1, "ok handler should still fire after failing one")


def test_bus_mixed_patterns() raises:
    """Exact and wildcard patterns coexist."""
    var bus = EventBus()
    var results = Python.list()
    var _make_handler = Python.evaluate(
        "lambda results, tag: lambda e,d: results.append(tag)"
    )

    bus.on("user.created", _make_handler(results, PythonObject("exact")))
    bus.on("user.*", _make_handler(results, PythonObject("wildcard")))

    bus.emit("user.created", PythonObject("d"))

    var _py_len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=_py_len(results))
    assert_true(n == 2, "both exact and wildcard should fire")


# ── Test runner ─────────────────────────────────────────────────────────


def test_wildcard_handlers_see_the_concrete_event() raises:
    """The first argument is the concrete event name, not the pattern.

    RedisBus and CrossProcessBus both deliver ``handler(topic, payload)``
    with the *concrete* topic — that is the whole point of "one callable
    can serve all three buses".  A handler registered on ``user.*`` must
    see ``user.created``, or the same callable silently misbehaves
    depending on which bus it was wired to.
    """
    var bus = EventBus()
    var results = Python.list()
    var _make = Python.evaluate("lambda rec: lambda e, d: rec.append(e)")
    bus.on("user.*", _make(results))
    bus.emit("user.created", PythonObject("x"))
    bus.emit("user.deleted", PythonObject("y"))
    var n = Int(py=Python.evaluate("lambda x: len(x)")(results))
    assert_true(n == 2, "both deliveries arrive")
    assert_true(
        String(results[PythonObject(0)]) == "user.created",
        "the first argument is the concrete event, got "
        + String(results[PythonObject(0)]),
    )
    assert_true(
        String(results[PythonObject(1)]) == "user.deleted",
        "each delivery names its own event, got "
        + String(results[PythonObject(1)]),
    )


def test_glob_edges_and_off_removes_the_named_handler() raises:
    """The ? metacharacter works, and off() removes the right handler.

    ``?`` is documented ("matches one byte") but no bus test ever
    exercised it; and ``off()`` with two handlers on one pattern must
    remove the *named* one — identity-test inversion removes the
    survivor instead.
    """
    assert_true(_glob_match("user.?", "user.1"), "? matches one byte")
    assert_true(
        not _glob_match("user.??", "user.1"), "? is exactly one byte"
    )
    assert_true(_glob_match("a*", "a"), "a bare trailing star matches")

    var bus = EventBus()
    var results = Python.list()
    var _gone = Python.evaluate("lambda rec: lambda e, d: rec.append('gone')")(
        results
    )
    var _keep = Python.evaluate("lambda rec: lambda e, d: rec.append('keep')")(
        results
    )
    bus.on("x.y", _gone)
    bus.on("x.y", _keep)
    bus.off("x.y", _gone)
    assert_true(bus.handler_count() == 1, "exactly one handler remains")
    bus.emit("x.y", PythonObject("z"))
    var n = Int(py=Python.evaluate("lambda x: len(x)")(results))
    assert_true(
        n == 1 and String(results[PythonObject(0)]) == "keep",
        "the named handler was removed, the survivor still fires",
    )


def main() raises:
    var tests = List[String]()
    tests.append("test_bus_create")
    tests.append("test_bus_on")
    tests.append("test_bus_emit_exact_match")
    tests.append("test_bus_emit_no_match")
    tests.append("test_bus_emit_wildcard_match")
    tests.append("test_bus_emit_multiple_handlers")
    tests.append("test_bus_off")
    tests.append("test_bus_off_nonexistent")
    tests.append("test_bus_emit_handler_error_isolated")
    tests.append("test_bus_mixed_patterns")
    tests.append("test_wildcard_handlers_see_the_concrete_event")
    tests.append("test_glob_edges_and_off_removes_the_named_handler")

    var passed: Int = 0
    var failed: Int = 0

    for i in range(len(tests)):
        var name = tests[i]
        try:
            if name == "test_bus_create":
                test_bus_create()
            if name == "test_bus_on":
                test_bus_on()
            if name == "test_bus_emit_exact_match":
                test_bus_emit_exact_match()
            if name == "test_bus_emit_no_match":
                test_bus_emit_no_match()
            if name == "test_bus_emit_wildcard_match":
                test_bus_emit_wildcard_match()
            if name == "test_bus_emit_multiple_handlers":
                test_bus_emit_multiple_handlers()
            if name == "test_bus_off":
                test_bus_off()
            if name == "test_bus_off_nonexistent":
                test_bus_off_nonexistent()
            if name == "test_bus_emit_handler_error_isolated":
                test_bus_emit_handler_error_isolated()
            if name == "test_wildcard_handlers_see_the_concrete_event":
                test_wildcard_handlers_see_the_concrete_event()
            if name == "test_glob_edges_and_off_removes_the_named_handler":
                test_glob_edges_and_off_removes_the_named_handler()
            if name == "test_bus_mixed_patterns":
                test_bus_mixed_patterns()
            passed += 1
            var _out2 = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")
            _ = _out2(PythonObject("  PASS: " + name + "\n"))
        except:
            failed += 1
            var _out2 = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")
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
