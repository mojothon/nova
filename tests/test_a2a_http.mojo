"""HTTP surface tests for A2AAgent.mount() (src/nova/a2a/http.mojo).

Mounts an A2AAgent on a Nova app and drives the full wire contract
through the in-process TestClient:

- GET  /a2a/card               -> AgentCard JSON
- POST /a2a/tasks              -> {"task_id", "status"}
- GET  /a2a/tasks/{id}         -> full task JSON
- POST /a2a/tasks/{id}/message -> echo task JSON
- GET  /a2a/tasks/{id}/stream  -> SSE event stream
"""

from std.python import Python, PythonObject

from json import loads
from json.value import Value

from nova.app import Nova
from nova.a2a import A2AAgent
from nova.agent.agent import _str_to_bytes
from nova.testing.client import TestClient, body_text


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _has_key(obj: Value, key: String) raises -> Bool:
    """True if the JSON object *obj* advertises *key*."""
    if not obj.is_object():
        return False
    var keys = obj.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def _frames_are_single_line_json(stream_body: String) raises -> Int:
    """Parse every ``data:`` line as its own JSON document.

    Returns how many frames parsed. The SSE frames are built as
    ``json.Value``, so their printed form is this implementation's
    responsibility rather than the Python serializer's. Two failures hide
    from substring assertions: a frame that is not valid JSON at all, and
    a frame whose printed form spans lines — SSE framing would then split
    one event into several malformed ones and every consumer breaks.
    """
    var spans = stream_body.split("\n")
    var lines = List[String]()
    for i in range(len(spans)):
        lines.append(String(spans[i]))
    var parsed = 0
    for j in range(len(lines)):
        var line = lines[j]
        if line == "":
            continue
        assert_true(
            line.startswith("data: "),
            "every non-blank SSE line is a frame: " + line,
        )
        var frame = loads(String(line[byte=6:]).copy())
        assert_true(frame.is_object(), "frame is a JSON object: " + line)
        assert_true(_has_key(frame, "type"), "frame carries a type: " + line)
        if String(frame["type"].string_value()) == "task:artifact":
            assert_true(
                _has_key(frame, "artifact"),
                "artifact frame carries its payload: " + line,
            )
        parsed += 1
    return parsed


def main() raises:
    var app = Nova()
    var agent = A2AAgent(
        name="http-agent", url="http://example.com/a2a", description="test"
    )
    agent.add_skill(
        "echo",
        "Echo skill",
        Python.evaluate("lambda params, task: {'text': 'echoed'}"),
        "Echoes the prompt back.",
    )
    agent.mount(app, "/a2a")
    var client = TestClient.from_app(app)

    # 1. card
    var r_card = client.get("/a2a/card")
    var card_body = body_text(r_card)
    assert_true(
        card_body.find('"name": "http-agent"') >= 0,
        "card carries the agent name: " + card_body,
    )
    assert_true(
        card_body.find('"skills"') >= 0, "card advertises skills: " + card_body
    )

    # 1b. well-known discovery endpoint (protocol-fixed, origin root)
    var r_well = client.get("/.well-known/agent-card.json")
    assert_true(r_well.status == 200, "well-known endpoint exists")
    var well_body = body_text(r_well)
    assert_true(
        well_body.find('"name": "http-agent"') >= 0,
        "well-known card carries the agent name: " + well_body,
    )
    assert_true(
        well_body.find('"skills"') >= 0,
        "well-known card advertises skills: " + well_body,
    )

    # 2. create task
    var r_create = client.post(
        "/a2a/tasks", body=_str_to_bytes('{"message": "hello"}')
    )
    var create_body = body_text(r_create)
    # Assert on the parsed document rather than on its printed form: this
    # reply is built as a json.Value, so it serializes compactly
    # (``{"task_id":"x"}``) where a Python dict used ``", "`` spacing. Same
    # JSON, different whitespace — and whitespace was never the contract.
    var create_v = loads(create_body)
    assert_true(
        String(create_v["status"].string_value()) == "completed",
        "create completes synchronously: " + create_body,
    )
    var task_id = String(create_v["task_id"].string_value())
    assert_true(task_id.find("task-") == 0, "task id prefix: " + task_id)

    # 3. get task
    var r_task = client.get("/a2a/tasks/" + task_id)
    var task_body = body_text(r_task)
    assert_true(
        task_body.find(task_id) >= 0, "task echoes its id: " + task_body
    )
    assert_true(
        task_body.find("hello") >= 0, "task carries the user message: " + task_body
    )
    assert_true(
        task_body.find('"messages"') >= 0,
        "task carries the exchange: " + task_body,
    )

    # 3b. one store, two doors: the task the request created is the one
    # the agent holds.  mount() used to share it by handing the HTTP
    # layer the Python dict itself; since V2-13 it shares the address of
    # the agent's Mojo cell (see nova.a2a.types.TaskTable).
    assert_true(
        agent.tasks.len() == 1,
        "the request created one task in the agent's store: "
        + String(agent.tasks.len()),
    )
    assert_true(
        agent.get_task_status(task_id) == "completed",
        "the agent sees the status the request set: "
        + agent.get_task_status(task_id),
    )
    var created = agent.get_task(task_id)
    var turns = created.messages.copy()
    assert_true(len(turns) == 2, "both turns are kept: " + String(len(turns)))

    # 4. append a message
    var r_msg = client.post(
        "/a2a/tasks/" + task_id + "/message",
        body=_str_to_bytes('{"message": "again"}'),
    )
    var msg_body = body_text(r_msg)
    assert_true(
        msg_body.find("again") >= 0, "message appended: " + msg_body
    )

    # 5. stream events
    # malformed bodies get the named 400 problem
    var rm = client.post("/a2a/tasks", body=_str_to_bytes("{not json"))
    assert_true(
        rm.status == 400,
        "malformed create is 400, got " + String(rm.status),
    )
    assert_true(
        body_text(rm).startswith('{"error"'),
        "create error body: " + body_text(rm),
    )
    var rm2 = client.post(
        "/a2a/tasks/" + task_id + "/message",
        body=_str_to_bytes("[broken"),
    )
    assert_true(
        rm2.status == 400,
        "malformed message is 400, got " + String(rm2.status),
    )
    assert_true(
        body_text(rm2).startswith('{"error"'),
        "message error body: " + body_text(rm2),
    )

    var r_stream = client.get("/a2a/tasks/" + task_id + "/stream")
    var stream_body = body_text(r_stream)
    assert_true(
        stream_body.find("data: ") >= 0, "SSE frames present: " + stream_body
    )
    assert_true(
        stream_body.find("task:created") >= 0,
        "created event: " + stream_body,
    )
    assert_true(
        stream_body.find("task:status") >= 0,
        "status events: " + stream_body,
    )
    assert_true(
        stream_body.find("task:artifact") >= 0,
        "artifact event: " + stream_body,
    )
    assert_true(
        stream_body.find("task:completed") >= 0,
        "completed event: " + stream_body,
    )
    assert_true(
        _frames_are_single_line_json(stream_body) >= 4,
        "each lifecycle frame is its own JSON document: " + stream_body,
    )

    # 6. unknown task -> 404
    var r_missing = client.get("/a2a/tasks/does-not-exist")
    assert_true(
        r_missing.status == 404, "unknown task 404s"
    )

    _test_a2a_push_notification(client, task_id)

    print("test_a2a_http: PASS (card/create/get/message/stream/404/push)")


def _spawn_push_sink() raises -> String:
    """Spawn a2a_push_sink.py, return its base URL."""
    var sub = Python.import_module("subprocess")
    var args = Python.list()
    args.append(PythonObject("python"))
    args.append(PythonObject("tests/a2a_push_sink.py"))
    args.append(PythonObject("0"))
    var proc = sub.Popen(
        args,
        stdout=sub.PIPE,
        stderr=sub.DEVNULL,
        universal_newlines=PythonObject(True),
    )
    var line = proc.stdout.readline()
    var port = String(line).strip()
    var setter = Python.evaluate(
        "lambda p: setattr(__import__('sys'), '_nova_test_push_proc', p)"
    )
    _ = setter(proc)
    return "http://127.0.0.1:" + port


def _test_a2a_push_notification(mut client: TestClient, tid: String) raises:
    """pushNotificationConfig registers a webhook; message completion
    fires a status-update POST to it (best-effort, failure-tolerant).
    """
    var sink = _spawn_push_sink()

    # 7a. register a webhook for the real task
    var r_reg = client.post(
        "/a2a/tasks/" + tid + "/pushNotificationConfig",
        body=_str_to_bytes('{"url": "' + sink + '/hook"}'),
    )
    assert_true(r_reg.status == 200, "push config registers: " + body_text(r_reg))
    var reg_body = loads(body_text(r_reg))
    assert_true(
        reg_body.is_object() and _has_key(reg_body, "registered")
        and reg_body["registered"].bool_value(),
        "registration acknowledges with {registered: true}: "
        + body_text(r_reg),
    )

    # 7b. unknown task -> 404; empty url -> 400
    var r_bad = client.post(
        "/a2a/tasks/no-such-task/pushNotificationConfig",
        body=_str_to_bytes('{"url": "http://127.0.0.1:1/x"}'),
    )
    assert_true(r_bad.status == 404, "push config on unknown task 404s")
    var r_empty = client.post(
        "/a2a/tasks/" + tid + "/pushNotificationConfig",
        body=_str_to_bytes('{"url": ""}'),
    )
    assert_true(r_empty.status == 400, "empty push url 400s")

    # 7c. completing a message fires the webhook
    var r_msg = client.post(
        "/a2a/tasks/" + tid + "/message",
        body=_str_to_bytes('{"message": "push me"}'),
    )
    assert_true(r_msg.status == 200, "message completes: " + body_text(r_msg))

    # Poll the sink until the webhook lands (the fire is synchronous in
    # the handler, but give the loop some slack anyway).
    var found = False
    var py_req = Python.evaluate(
        "lambda u: __import__('urllib.request', fromlist=['urlopen'])"
        ".urlopen(u, timeout=2)"
    )
    for _i in range(25):
        var raw = py_req(sink + "/received")
        var got = String(raw.read().decode())
        if got.find("status-update") >= 0:
            assert_true(got.find(tid) >= 0, "push carries the task id: " + got)
            assert_true(got.find("completed") >= 0, "push is terminal: " + got)
            assert_true(got.find("/hook") >= 0, "push hit the registered path")
            found = True
            break
        var sleep = Python.evaluate("lambda s: __import__('time').sleep(s)")
        _ = sleep(0.2)
    assert_true(found, "webhook received a completed status-update")

    # cleanup
    var killer = Python.evaluate(
        "lambda p: p.terminate()"
    )
    _ = killer(Python.import_module("sys")._nova_test_push_proc)
