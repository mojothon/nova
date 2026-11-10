"""Regression net for the agent approval gate — the human-in-the-loop
pause/resume machinery that the ``/agent`` HTTP handlers drive.

Both modules (``agent.http_approval`` 417 lines, plus the approval
half of ``agent.state_cell``) had zero test references.  Covered here:

* ``ApprovalGate.decide`` — the three answers of the HITL gate:
  ungated agents approve everything, gated agents wait until the tool
  has a recorded approval, and an approval recorded for one tool does
  not open the gate for another;
* the ``/agent`` handlers over the in-process ``TestClient``: 503 when
  the agent is not configured, 404 for unknown approval ids (before
  any LLM is consulted), the ``status`` document shape, the full
  reject flow (200 / status flips / second reject 409), and approve's
  409 on an already-decided approval;
* SQLite durability: an approval persisted to disk survives a full
  store reset and is lazily recovered into the live store on first
  access.

The approve 200 path (agent replay) needs a live LLM and is exercised
by ``tests/test_agent.mojo`` through the OpenAI mock server; everything
here runs offline.
"""

from std.python import Python, PythonObject

from nova.agent.http import register_agent
from nova.agent.http_state import _approval_put, agent_cell
from nova.agent.state_cell import (
    ApprovalEntry,
    ApprovalGate,
    agent_state_reset,
)
from nova.agent.store import AgentPersistence, persist_upsert_approval
from nova.app import Nova
from nova.testing.client import TestClient, body_text
from nova.agent.agent import _str_to_bytes
from nova.testing.check import check


def _configured_cell() raises:
    """Reset the store, then mark the agent as configured (no LLM)."""
    agent_state_reset()
    agent_cell()[].cfg_set("llm_url", "http://127.0.0.1:9/v1")


def _pending_entry(tool: String) -> ApprovalEntry:
    var entry = ApprovalEntry()
    entry.message = "run " + tool
    entry.tool_name = tool
    entry.tool_args = "{}"
    entry.tool_call_id = "call-1"
    entry.task_id = "task-1"
    entry.status = "pending"
    entry.decided = "no"
    return entry


# ── ApprovalGate semantics ────────────────────────────────────────


def case_gate_ungated_approves_everything() raises:
    agent_state_reset()
    var gate = ApprovalGate(agent_cell(), True)
    check(gate.decide("shell") == "approve", "ungated: shell approved")
    check(
        gate.decide("drop_table") == "approve",
        "ungated: anything approved",
    )


def case_gate_waits_without_approval() raises:
    agent_state_reset()
    agent_cell()[].cfg_set("require_approval", "1")
    var gate = ApprovalGate(agent_cell(), True)
    check(gate.decide("shell") == "wait", "gated: unapproved tool waits")
    check(gate.decide("other") == "wait", "gated: second tool waits too")


def case_gate_opens_only_for_the_approved_tool() raises:
    agent_state_reset()
    agent_cell()[].cfg_set("require_approval", "1")
    var entry = _pending_entry("shell")
    entry.status = "approved"
    entry.decided = "yes"
    _approval_put("appr-shell", entry)
    var gate = ApprovalGate(agent_cell(), True)
    check(
        gate.decide("shell") == "approve",
        "gated: the approved tool opens",
    )
    check(
        gate.decide("other") == "wait",
        "gated: another tool still waits",
    )


# ── handlers: configuration gate ──────────────────────────────────


def case_handlers_refuse_unconfigured_agent() raises:
    agent_state_reset()
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)

    var r = client.post("/agent/appr-x/approve", body=_str_to_bytes("{}"))
    check(r.status == 503, "unconfigured approve is 503")
    var r2 = client.post("/agent/appr-x/reject", body=_str_to_bytes("{}"))
    check(r2.status == 503, "unconfigured reject is 503")
    var r3 = client.get("/agent/appr-x")
    check(r3.status == 503, "unconfigured status is 503")


def case_unknown_approval_is_404() raises:
    _configured_cell()
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)

    var r = client.get("/agent/appr-nope")
    check(r.status == 404, "unknown status is 404")
    check(
        body_text(r).find("unknown approval_id") >= 0,
        "the body names the problem",
    )
    var r2 = client.post("/agent/appr-nope/approve", body=_str_to_bytes("{}"))
    check(r2.status == 404, "unknown approve is 404")
    var r3 = client.post("/agent/appr-nope/reject", body=_str_to_bytes("{}"))
    check(r3.status == 404, "unknown reject is 404")
# ── handlers: the offline lifecycle ───────────────────────────────


def case_status_shape_for_pending() raises:
    _configured_cell()
    _approval_put("appr-st", _pending_entry("shell"))
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)

    var r = client.get("/agent/appr-st")
    check(r.status == 200, "pending status is 200")
    var body = body_text(r)
    check(body.find('"status":"pending"') >= 0, "status carries pending")
    check(body.find("appr-st") >= 0, "status carries the id")
    check(body.find('"name":"shell"') >= 0, "status names the tool")


def case_reject_flow() raises:
    _configured_cell()
    _approval_put("appr-rej", _pending_entry("shell"))
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)

    var r = client.post("/agent/appr-rej/reject", body=_str_to_bytes("{}"))
    check(r.status == 200, "rejecting a pending approval is 200")
    check(
        body_text(r).find('"status":"rejected"') >= 0,
        "the reply says rejected",
    )

    var r2 = client.get("/agent/appr-rej")
    check(
        body_text(r2).find('"status":"rejected"') >= 0,
        "status flips to rejected",
    )

    var r3 = client.post("/agent/appr-rej/reject", body=_str_to_bytes("{}"))
    check(r3.status == 409, "second reject is 409")
    check(
        body_text(r3).find("already decided (rejected)") >= 0,
        "409 names the decision",
    )


def case_approve_409_on_decided() raises:
    _configured_cell()
    var entry = _pending_entry("shell")
    entry.status = "rejected"
    entry.decided = "yes"
    _approval_put("appr-dec", entry)
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)

    var r = client.post("/agent/appr-dec/approve", body=_str_to_bytes("{}"))
    check(r.status == 409, "approving a decided approval is 409")


# ── SQLite durability ─────────────────────────────────────────────


def case_sqlite_recovery_after_reset() raises:
    """A persisted approval survives a full store reset."""
    var tmp = Python.import_module("tempfile")
    var os_mod = Python.import_module("os")
    # mkstemp returns (fd, path); close the descriptor right away -- only
    # the path is wanted, SQLite opens the file itself.
    var mk = tmp.mkstemp(suffix=".sqlite3")
    _ = os_mod.close(Int(py=mk[0]))
    var path = String(py=mk[1])

    agent_state_reset()
    var cell = agent_cell()
    cell[].cfg_set("llm_url", "http://127.0.0.1:9/v1")
    cell[].cfg_set("db_path", path)

    # Persist straight to disk (the same row a pause would write), then
    # reset the whole store -- approvals, config slots and the cached
    # connection all go away.
    var p = AgentPersistence(path)
    _ = persist_upsert_approval(
        p.conn,
        "appr-disk",
        "run shell",  # message
        "shell",  # tool_name
        "{}",  # tool_args
        "call-1",  # tool_call_id
        "task-1",  # task_id
        "pending",  # status
        "no",  # decided
    )
    agent_state_reset()

    # Fresh process state: configure again, same db path.
    agent_cell()[].cfg_set("llm_url", "http://127.0.0.1:9/v1")
    agent_cell()[].cfg_set("db_path", path)
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)

    # status never saw this id in memory -- recovery must come from disk.
    var r = client.get("/agent/appr-disk")
    check(r.status == 200, "disk-only approval is recovered lazily")
    var body = body_text(r)
    check(
        body.find('"status":"pending"') >= 0,
        "recovered entry keeps its status: " + body,
    )
    check(body.find('"name":"shell"') >= 0, "recovered entry keeps its tool")
    _ = os_mod.unlink(path)


# ── main ──────────────────────────────────────────────────────────


def main() raises:
    print()
    print("=== agent approval regression net ===")
    print()

    case_gate_ungated_approves_everything()
    case_gate_waits_without_approval()
    case_gate_opens_only_for_the_approved_tool()
    case_handlers_refuse_unconfigured_agent()
    case_unknown_approval_is_404()
    case_status_shape_for_pending()
    case_reject_flow()
    case_approve_409_on_decided()
    case_sqlite_recovery_after_reset()

    print()
    print("all agent approval cases passed")
