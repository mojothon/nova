"""Unit tests for the A2A Client (src/nova/a2a/client.mojo).

Spawns ``tests/a2a_mock_server.py`` — a mock remote A2A agent — and
drives ``A2AClient`` through its full wire surface:

- fetch_card: agent card JSON (name/skills/capabilities)
- create_task: task id minted on the remote side
- get_task / get_task_status: task lifecycle (completed)
- extract_artifact_text: joins artifact text parts
- send_message: appends a message to an existing task
- unknown task id: HTTP 404 surfaces as Error
"""

from std.collections import List
from std.python import Python, PythonObject
from json.prelude import loads

from nova.a2a.client import _origin_url
from nova.a2a import A2AClient
from nova.testing.check import check


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _set_sys(key: String, value: PythonObject) raises:
    var sys = Python.import_module("sys")
    Python.evaluate("lambda s, k, v: s.__setattr__(k, v)")(
        sys, PythonObject(key), value
    )


def _get_sys(key: String) raises -> PythonObject:
    var sys = Python.import_module("sys")
    return Python.evaluate("lambda s, k: s.__getattribute__(k)")(sys, PythonObject(key))


def _has_sys(key: String) raises -> Bool:
    var sys = Python.import_module("sys")
    var has = Python.evaluate("lambda s, k: int(hasattr(s, k))")(sys, PythonObject(key))
    return Int(py=has) == 1


def _start_server() raises -> String:
    """Spawn a2a_mock_server.py and return its base URL."""
    if _has_sys("_nova_test_a2a_port"):
        var port = _get_sys("_nova_test_a2a_port")
        return "http://127.0.0.1:" + String(port) + "/a2a"
    var sub = Python.import_module("subprocess")
    var args = Python.list()
    args.append(PythonObject("python"))
    args.append(PythonObject("tests/a2a_mock_server.py"))
    args.append(PythonObject("0"))
    var proc = sub.Popen(
        args,
        stdout=sub.PIPE,
        stderr=sub.DEVNULL,
        universal_newlines=PythonObject(True),
    )
    var line = proc.stdout.readline()
    var port = String(line).strip()
    _set_sys("_nova_test_a2a_port", PythonObject(port))
    _set_sys("_nova_test_a2a_proc", proc)
    return "http://127.0.0.1:" + port + "/a2a"


def _stop_server() raises:
    if _has_sys("_nova_test_a2a_proc"):
        var proc = _get_sys("_nova_test_a2a_proc")
        Python.evaluate("lambda p: p.terminate()")(proc)


# ══════════════════════════════════════════════════════════════════════════════
# Tests
# ══════════════════════════════════════════════════════════════════════════════


def test_a2a_client() raises:
    var base = _start_server()
    var client = A2AClient(base, timeout_ms=8_000)

    # 1. fetch_card → agent card JSON.
    var card = client.fetch_card()
    var card_val = loads(card)
    assert_true(
        card.find("mock-researcher") >= 0,
        "card names the agent: " + card,
    )
    assert_true(
        card_val["protocolVersion"].string_value() == "0.3.0",
        "card protocol version: " + card,
    )

    # 1b. discover → AgentCard via the standard well-known endpoint
    #     (origin root, independent of the /a2a mount path).
    var disc = client.discover()
    assert_true(
        disc.find("mock-researcher") >= 0,
        "well-known discovery names the agent: " + disc,
    )
    assert_true(
        disc.find("summarize") >= 0,
        "well-known discovery carries skills: " + disc,
    )

    # 2. create_task → remote task id.
    var task_id = client.create_task("hello world")
    assert_true(task_id.find("task-") == 0, "task id prefix: " + task_id)

    # 3. get_task → task JSON with completed status.
    var task_json = client.get_task(task_id)
    assert_true(
        task_json.find('"status": "completed"') >= 0,
        "task completed: " + task_json,
    )

    # 4. get_task_status → "completed".
    var status = client.get_task_status(task_id)
    assert_true(status == "completed", "status: " + status)

    # 5. extract_artifact_text → "Result for: hello world".
    var text = client.extract_artifact_text(task_json)
    assert_true(text == "Result for: hello world", "artifact text: '" + text + "'")

    # 6. send_message → task JSON with the extra message.
    var updated = client.send_message(task_id, "more detail")
    assert_true(updated.find("more detail") >= 0, "message appended: " + updated)

    # 7. Unknown task id → Error (HTTP 404).
    var raised = False
    try:
        _ = client.get_task("task-nope")
    except:
        raised = True
    assert_true(raised, "unknown task → Error")

    # 8. extract_artifact_text on a bare object → "".
    var empty = client.extract_artifact_text('{"status":"working"}')
    assert_true(empty == "", "no artifacts → empty string")


def test_a2a_stream_task() raises:
    """SSE streaming mode: one request yields the whole event sequence."""
    var base = _start_server()
    var client = A2AClient(base, timeout_ms=8_000)
    var task_id = client.create_task("stream me")
    var events = client.stream_task(task_id)
    assert_true(
        len(events) >= 4,
        "at least created/status/artifact/completed: " + String(len(events)),
    )
    var joined = ""
    for i in range(len(events)):
        joined += events[i] + "\n"
    assert_true(
        joined.find('"type": "task:created"') >= 0,
        "created event: " + joined,
    )
    assert_true(
        joined.find('"type": "task:status"') >= 0,
        "status event: " + joined,
    )
    assert_true(
        joined.find('"type": "task:artifact"') >= 0,
        "artifact event: " + joined,
    )
    assert_true(
        joined.find('"type": "task:completed"') >= 0,
        "completed event: " + joined,
    )
    assert_true(
        events[0].find(task_id) >= 0,
        "created event carries the task id: " + events[0],
    )




def test_a2a_client_unit_edges() raises:
    """Degenerate-scheme URL stripping and the zero-retry policy.

    ``_origin_url`` must still strip when the scheme is empty
    (``://host/path``) or the path is empty (``https:///``):
    ``< 0`` flips to ``<= 0`` leave the URL untouched and the
    discovery path would then be joined against the full URL.
    ``max_retries=0`` must produce the PRISTINE default policy
    (backoff 0.5), not a rebuilt one with backoff 0.25 — the two
    are indistinguishable while no retries happen and silently
    differ the moment someone enables them.
    """
    check(_origin_url("://host/path") == "://host", "empty scheme still strips")
    check(_origin_url("https:///") == "https://", "empty path strips to origin root")
    var client = A2AClient("https://example.com/mount", max_retries=0)
    var policy = client.policy()
    check(policy.max_retries == 0, "zero retries stay zero")
    check(policy.backoff_factor == 0.5, "zero retries keep the default backoff")

    # A 404 from the remote surfaces with the A2A HTTP envelope.
    var base = _start_server()
    var notfound = A2AClient(base, max_retries=0)
    var nf_raised = False
    var nf_msg = ""
    try:
        _ = notfound.get_task("ghost-task")
    except e:
        nf_raised = True
        nf_msg = String(e)
    check(nf_raised, "a missing task lookup raises")
    check(
        nf_msg.startswith("A2A HTTP "),
        "the HTTP error carries its envelope prefix: " + nf_msg,
    )

    # The POST path carries the same envelope.
    var post_raised = False
    var post_msg = ""
    try:
        _ = notfound.send_message("ghost-task", "hi")
    except e:
        post_raised = True
        post_msg = String(e)
    check(post_raised, "a missing task update raises")
    check(
        post_msg.startswith("A2A HTTP "),
        "the POST error carries its envelope prefix: " + post_msg,
    )

def test_a2a_push_notification(mut client: A2AClient) raises:
    """Set_push_notification registers a webhook for a task."""
    var tid = client.create_task("push me")
    var reply = client.set_push_notification(
        tid, "http://127.0.0.1:1/hook"
    )
    var val = loads(reply)
    check(
        val["registered"].bool_value(),
        "mock server acknowledges the registration: " + reply,
    )


def main() raises:
    try:
        test_a2a_client()
        test_a2a_stream_task()
        test_a2a_client_unit_edges()
        var push_client = A2AClient(_start_server(), timeout_ms=8_000)
        test_a2a_push_notification(push_client)
        print("test_a2a_client: PASS (8 cases + stream + push)")
    except e:
        _stop_server()
        print("test_a2a_client: FAIL — " + String(e))
        raise Error("test_a2a_client FAILED")
    _stop_server()
