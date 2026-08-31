"""HTTP surface tests for A2AAgent.mount() (src/nova/a2a/http.mojo).

Mounts an A2AAgent on a Nova app and drives the full wire contract
through the in-process TestClient:

- GET  /a2a/card               -> AgentCard JSON
- POST /a2a/tasks              -> {"task_id", "status"}
- GET  /a2a/tasks/{id}         -> full task JSON
- POST /a2a/tasks/{id}/message -> echo task JSON
- GET  /a2a/tasks/{id}/stream  -> SSE event stream
"""

from std.python import Python

from json import loads

from nova.app import Nova
from nova.a2a import A2AAgent
from nova.agent.agent import _str_to_bytes
from nova.testing.client import TestClient, body_text


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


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
    assert_true(
        create_body.find('"status": "completed"') >= 0,
        "create completes synchronously: " + create_body,
    )
    var create_v = loads(create_body)
    var task_id = String(create_v["task_id"].string_value())

    # 3. get task
    var r_task = client.get("/a2a/tasks/" + task_id)
    var task_body = body_text(r_task)
    assert_true(
        task_body.find(task_id) >= 0, "task echoes its id: " + task_body
    )
    assert_true(
        task_body.find("hello") >= 0, "task carries the user message: " + task_body
    )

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

    # 6. unknown task -> 404
    var r_missing = client.get("/a2a/tasks/does-not-exist")
    assert_true(
        r_missing.status == 404, "unknown task 404s"
    )

    print("test_a2a_http: PASS (card/create/get/message/stream/404)")
