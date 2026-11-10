"""Regression net for the agent SSE event bus — ``agent.http_events``.

The module was only ever *executed indirectly* (``http_approval`` calls
``_emit_approval_event`` on pause/reject), so its own contracts were
never asserted: the exact SSE frame format, the replay history, the
fan-out to live subscribers, the slow-consumer watchdog, and the
``?token=`` / ``Bearer`` guard on ``GET /agent/events``.

Covered here:

* ``_build_frame`` — ``event: <type>\ndata: <json>\n\n`` with compact
  JSON (no spaces), ``type``/``approval_id`` always present, ``tool`` /
  ``content`` / ``error`` *omitted* when empty (not sent as ``null``),
  and non-ASCII kept as-is;
* ``_emit_approval_event`` — appends to the bounded replay history and
  fans out to every open subscriber;
* the history cap — ``sse_history_max`` trims the oldest frames;
* the slow-consumer watchdog — a subscriber whose queue is at
  ``SSE_SUBSCRIBER_QUEUE_MAX`` is marked ``closed`` and retired, while
  healthy subscribers keep receiving;
* ``_sse_register`` / ``_sse_close`` — register, retire by identity (a
  look-alike twin dict survives), idempotent close;
* ``GET /agent/events`` — 401 without the configured token, 401 with a
  wrong one (both the ``Authorization: Bearer`` header and the
  ``?token=`` query channel).

Not covered: ``AgentEventSource.next`` — it needs a ``flare`` ``Cancel``
value, and flare ships as a compiled ``.mojoc`` with no source in the
environment and no in-tree construction precedent to copy.
"""

from std.python import Python, PythonObject

from nova.agent.http import register_agent
from nova.agent.http_events import (
    _build_frame,
    _emit_approval_event,
    _sse_close,
    _sse_register,
)
from nova.agent.http_state import agent_cell
from nova.agent.state_cell import agent_state_reset
from nova.app import Nova
from nova.http.headers import HeaderMap
from nova.http.sse import SSE_SUBSCRIBER_QUEUE_MAX, new_subscriber_queue
from nova.testing.check import check
from nova.testing.client import TestClient


def _reset() raises:
    agent_state_reset()
    agent_cell()[].cfg_set("llm_url", "http://127.0.0.1:9/v1")


def _sub() raises -> PythonObject:
    var s = Python.dict()
    _ = s.__setitem__("queue", value=new_subscriber_queue())
    _ = s.__setitem__("closed", value=PythonObject(False))
    return s


# ── frame format ──────────────────────────────────────────────────


def case_frame_shape_minimal() raises:
    var f = _build_frame("approval.paused", "appr-1")
    check(
        f
        == 'event: approval.paused\ndata: {"type":"approval.paused",'
        '"approval_id":"appr-1"}\n\n',
        "minimal frame is byte-exact: " + f,
    )


def case_frame_omits_empty_fields() raises:
    var f = _build_frame("approval.paused", "appr-1", tool_name="shell")
    check(f.find('"tool"') >= 0, "tool present when named")
    check(f.find('"content"') < 0, "empty content is omitted, not null")
    check(f.find('"error"') < 0, "empty error is omitted, not null")
    check(f.find("null") < 0, "no nulls in the compact payload")


def case_frame_carries_tool_and_content() raises:
    var f = _build_frame(
        "approval.completed",
        "appr-2",
        tool_name="shell",
        tool_args='{"cmd":"ls"}',
        content="已批准",
    )
    check(f.find("已批准") >= 0, "non-ASCII content is kept as-is")
    check(f.find('"error"') < 0, "still no empty-field noise")
    check(f.find('"arguments"') >= 0, "tool carries its arguments")


# ── history + fan-out ─────────────────────────────────────────────


def case_emit_records_history_and_fans_out() raises:
    _reset()
    var s = _sub()
    _sse_register(agent_cell(), s)

    _emit_approval_event("approval.paused", "appr-h", tool_name="shell")
    var cell = agent_cell()
    check(len(cell[].sse_history) == 1, "one frame in the replay history")
    var q = s.get(PythonObject("queue"))
    check(Int(py=q.__len__()) == 1, "subscriber queue received the frame")
    var got = String(q[PythonObject(0)])
    check(
        got.find("event: approval.paused") == 0,
        "the queued bytes are the full frame",
    )

    _emit_approval_event("approval.rejected", "appr-h", tool_name="shell")
    check(len(agent_cell()[].sse_history) == 2, "second frame recorded")
    check(Int(py=q.__len__()) == 2, "second frame fanned out")
    _sse_close(agent_cell(), s)


def case_history_is_bounded() raises:
    _reset()
    agent_cell()[].cfg_set("sse_history_max", "3")
    for i in range(5):
        _emit_approval_event("approval.paused", "appr-" + String(i))
    var cell = agent_cell()
    var n = len(cell[].sse_history)
    check(n == 3, "history trims to the cap, got " + String(n))
    check(
        String(cell[].sse_history[2]).find("appr-4") >= 0,
        "the newest frame survives",
    )


def case_slow_consumer_retired() raises:
    _reset()
    var slow = _sub()
    var fast = _sub()
    _sse_register(agent_cell(), slow)
    _sse_register(agent_cell(), fast)

    # Fill the slow consumer to the cap: the writer must retire it
    # instead of feeding it silent gaps.
    var q = slow.get(PythonObject("queue"))
    for _ in range(SSE_SUBSCRIBER_QUEUE_MAX):
        _ = q.append(PythonObject("x"))
    _emit_approval_event("approval.paused", "appr-slow")

    check(
        Int(py=slow.get(PythonObject("closed"))) == 1,
        "stalled subscriber is marked closed",
    )
    check(
        Int(py=fast.get(PythonObject("closed"))) == 0,
        "healthy subscriber stays open",
    )
    check(
        Int(py=fast.get(PythonObject("queue")).__len__()) == 1,
        "healthy subscriber still received the frame",
    )
    check(
        len(agent_cell()[].subscribers) == 1,
        "stalled subscriber retired from the fan-out list",
    )
    _sse_close(agent_cell(), fast)


def case_close_is_identity_based_and_idempotent() raises:
    _reset()
    var s = _sub()
    _sse_register(agent_cell(), s)
    var twin = _sub()  # same shape, different identity
    _sse_register(agent_cell(), twin)

    _sse_close(agent_cell(), s)
    check(Int(py=s.get(PythonObject("closed"))) == 1, "closed target marked")
    check(
        Int(py=twin.get(PythonObject("closed"))) == 0,
        "look-alike twin survives (identity, not equality)",
    )
    check(len(agent_cell()[].subscribers) == 1, "only the target was retired")
    # Idempotent: a second close must not remove the twin either.
    _sse_close(agent_cell(), s)
    check(len(agent_cell()[].subscribers) == 1, "second close is a no-op")
    _sse_close(agent_cell(), twin)


# ── GET /agent/events auth ────────────────────────────────────────


def case_events_requires_token() raises:
    _reset()
    agent_cell()[].cfg_set("sse_token", "s3cret")
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)

    var r = client.get("/agent/events")
    check(r.status == 401, "no token is 401")

    var bad_header = HeaderMap()
    bad_header.set("authorization", "Bearer wrong")
    var r2 = client.get("/agent/events", headers=bad_header^)
    check(r2.status == 401, "wrong Bearer token is 401")

    var r3 = client.get("/agent/events?token=wrong")
    check(r3.status == 401, "wrong ?token= is 401")


def main() raises:
    print()
    print("=== agent SSE event bus regression net ===")
    print()

    case_frame_shape_minimal()
    case_frame_omits_empty_fields()
    case_frame_carries_tool_and_content()
    case_emit_records_history_and_fans_out()
    case_history_is_bounded()
    case_slow_consumer_retired()
    case_close_is_identity_based_and_idempotent()
    case_events_requires_token()

    print()
    print("all agent SSE event cases passed")
