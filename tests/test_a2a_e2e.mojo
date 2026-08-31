"""Cross-process end-to-end test for the A2A protocol.

Requires ``tests/nova_a2a_app.mojo`` to be built, spawned, and left
running on ``127.0.0.1:18090`` — ``tests/run_tests.sh`` section 71
orchestrates the build/spawn/kill lifecycle.  This file then drives a
remote ``A2AClient`` against that genuinely separate Nova process:

- fetch_card / discover: AgentCard over the wire (name, skills, caps)
- create_task -> get_task -> get_task_status: full task lifecycle
- extract_artifact_text: artifact text parts joined
- send_message: append to an existing task
- stream_task: SSE event sequence (created/status/artifact/completed)
- unknown task id: HTTP 404 surfaces as an Error
"""
from std.collections import List
from std.python import Python, PythonObject

from nova.a2a import A2AClient


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _sleep_ms(ms: Int) raises:
    var time = Python.import_module("time")
    _ = time.sleep(PythonObject(ms) / PythonObject(1000.0))


def _wait_ready() raises:
    """Poll the remote agent card until the e2e server answers (60s max)."""
    var client = A2AClient("http://127.0.0.1:18090/a2a", timeout_ms=2_000)
    for _ in range(60):
        try:
            var card = client.fetch_card()
            if card.find("nova-e2e-agent") >= 0:
                return
        except:
            pass
        _sleep_ms(1000)
    raise Error("A2A e2e server did not become ready on 127.0.0.1:18090")


# ══════════════════════════════════════════════════════════════════════════════
# Tests
# ══════════════════════════════════════════════════════════════════════════════


def test_card_and_discovery() raises:
    """AgentCard is served on /a2a/card and at the protocol-fixed path."""
    var client = A2AClient("http://127.0.0.1:18090/a2a")
    var card = client.fetch_card()
    assert_true(card.find("nova-e2e-agent") >= 0, "card name: " + card)
    assert_true(card.find('"echo"') >= 0, "card skills: " + card)
    assert_true(card.find("capabilities") >= 0, "card capabilities: " + card)

    var well_known = client.discover()
    assert_true(
        well_known.find("nova-e2e-agent") >= 0,
        "well-known discovery card: " + well_known,
    )


def test_task_lifecycle() raises:
    """Create -> completed task with a text artifact (echoed message)."""
    var client = A2AClient("http://127.0.0.1:18090/a2a")

    var task_id = client.create_task("hello e2e")
    assert_true(task_id.startswith("task-"), "task id minted: " + task_id)

    var task_json = client.get_task(task_id)
    assert_true(task_json.find(task_id) >= 0, "task echoes its id: " + task_json)
    assert_true(task_json.find("hello e2e") >= 0, "user message present")
    assert_true(task_json.find("completed") >= 0, "task completed: " + task_json)

    var status = client.get_task_status(task_id)
    assert_true(status == "completed", "status is completed, got " + status)

    var artifact = client.extract_artifact_text(task_json)
    assert_true(
        artifact == "Result for: hello e2e",
        "artifact text: '" + artifact + "'",
    )


def test_send_message() raises:
    """Appending a message advances history and echoes the updated task."""
    var client = A2AClient("http://127.0.0.1:18090/a2a")
    var task_id = client.create_task("seed")

    var updated = client.send_message(task_id, "again")
    assert_true(updated.find("again") >= 0, "message appended: " + updated)
    assert_true(updated.find("Result for: again") >= 0, "artifact regenerated")

    # The task still resolves after the append.
    var status = client.get_task_status(task_id)
    assert_true(status == "completed", "task stays completed, got " + status)


def test_stream_task() raises:
    """SSE stream replays created/status/artifact/completed for one task."""
    var client = A2AClient("http://127.0.0.1:18090/a2a")
    var task_id = client.create_task("stream me")

    var events = client.stream_task(task_id)
    var joined = ""
    for i in range(len(events)):
        joined += events[i]
    assert_true(joined.find("task:created") >= 0, "created event: " + joined)
    assert_true(joined.find("task:status") >= 0, "status events: " + joined)
    assert_true(joined.find("task:artifact") >= 0, "artifact event: " + joined)
    assert_true(joined.find("task:completed") >= 0, "completed event: " + joined)


def test_unknown_task_404() raises:
    """An unknown task id surfaces as an Error (HTTP 404)."""
    var client = A2AClient("http://127.0.0.1:18090/a2a")
    var raised = False
    try:
        _ = client.get_task("does-not-exist")
    except:
        raised = True
    assert_true(raised, "unknown task id must raise")


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def main() raises:
    _wait_ready()
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_card_and_discovery")
    tests.append("test_task_lifecycle")
    tests.append("test_send_message")
    tests.append("test_stream_task")
    tests.append("test_unknown_task_404")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_card_and_discovery":
                test_card_and_discovery()
            elif name == "test_task_lifecycle":
                test_task_lifecycle()
            elif name == "test_send_message":
                test_send_message()
            elif name == "test_stream_task":
                test_stream_task()
            elif name == "test_unknown_task_404":
                test_unknown_task_404()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
