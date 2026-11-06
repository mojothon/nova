"""AgentStateCell invariants — approval-table bound + SSE history cap.

Why this file exists: the approval table and the SSE replay history both
used to grow without bound on a long-lived agent process, and both scans
(``tool_approved`` / ``approval_id_for_message``) walked whatever the
table held. These tests pin the bounds and the scan semantics:

- ``approval_put`` past the cap (``approval_table_max``, default 128)
  drops the oldest *terminal* entries first (rejected/completed/failed —
  no scan or decision path can act on them); only an all-in-flight table
  drops pending entries, oldest first. Terminal entries stay readable
  until the table actually needs the room: ``GET /agent/{id}`` reporting
  ``completed`` is documented behaviour and must keep working.
- ``sse_append`` is bounded by ``sse_history_max`` (default 256); the
  oldest frames drop first and order is preserved.
- scan semantics are unchanged: ``tool_approved`` matches only
  ``approved`` entries, ``approval_id_for_message`` matches only
  ``pending``/``approved`` — a terminal entry neither grants a tool nor
  blocks a fresh run of the same message.

Run: pixi run mojo run -I src tests/test_agent_state_cell.mojo
"""

from nova.agent.state_cell import AgentStateCell, ApprovalEntry


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _entry(status: String) -> ApprovalEntry:
    var e = ApprovalEntry()
    e.set_field("message", "m")
    e.set_field("tool_name", "greet")
    e.set_field("status", status)
    return e


def test_approval_put_bounds_the_table() raises:
    var cell = AgentStateCell()
    for i in range(150):
        cell.approval_put(
            "a" + String(i), _entry("pending")
        )
    assert_true(
        len(cell.approval_order) <= 128,
        "table grew past the default cap: " + String(len(cell.approval_order)),
    )
    assert_true(len(cell.approval_order) == 128, "cap not exact")
    assert_true(
        cell.approval_order[0] == "a" + String(150 - 128),
        "oldest pending entry should have been dropped",
    )
    assert_true(cell.approval_has("a149"), "newest entry dropped")


def test_approval_shrink_prefers_terminal_entries() raises:
    var cell = AgentStateCell()
    for i in range(128):
        cell.approval_put(
            "a" + String(i), _entry("pending")
        )
    # Mark the oldest 20 terminal: they are dead state and must be the
    # first to go when a new entry needs room.
    for i in range(20):
        cell.approval_set_field("a" + String(i), "status", "completed")
    cell.approval_put("a128", _entry("pending"))
    assert_true(len(cell.approval_order) <= 128, "cap not held")
    assert_true(
        cell.approval_has("a20"), "pending entry was dropped before terminal ones"
    )
    assert_true(
        not cell.approval_has("a0"),
        "oldest terminal entry should have been dropped first",
    )
    assert_true(cell.approval_has("a128"), "newest entry dropped")


def test_terminal_entry_stays_readable_until_evicted() raises:
    # GET /agent/{id} reporting "completed" is documented behaviour —
    # the entry must remain in the table after the terminal write.
    var cell = AgentStateCell()
    cell.approval_put("a0", _entry("pending"))
    cell.approval_set_field("a0", "status", "completed")
    assert_true(cell.approval_has("a0"), "terminal entry vanished too early")
    assert_true(
        cell.approval_field("a0", "status") == "completed",
        "terminal status not readable",
    )


def test_scan_semantics_ignore_terminal_entries() raises:
    var cell = AgentStateCell()
    # A completed entry neither grants its tool ...
    cell.approval_put("done", _entry("completed"))
    cell.approval_set_field("done", "decided", "yes")
    assert_true(
        not cell.tool_approved("greet"),
        "terminal entry granted tool_approved",
    )
    # ... nor blocks a fresh run of the same message.
    assert_true(
        cell.approval_id_for_message("m") == "",
        "terminal entry blocked approval_id_for_message",
    )
    # The in-flight states still do both.
    cell.approval_put("live", _entry("approved"))
    cell.approval_set_field("live", "decided", "yes")
    assert_true(cell.tool_approved("greet"), "approved entry not matched")
    assert_true(
        cell.approval_id_for_message("m") == "live",
        "in-flight entry not matched by message",
    )


def test_sse_history_capped_by_config() raises:
    var cell = AgentStateCell()
    cell.cfg_set("sse_history_max", "5")
    for i in range(8):
        cell.sse_append("f" + String(i))
    var hist = cell.sse_history_slice()
    assert_true(len(hist) == 5, "cap not held: " + String(len(hist)))
    assert_true(hist[0] == "f3", "oldest frame not dropped first")
    assert_true(hist[4] == "f7", "newest frame not kept")


def test_sse_history_default_cap() raises:
    var cell = AgentStateCell()
    for i in range(300):
        cell.sse_append("f" + String(i))
    var hist = cell.sse_history_slice()
    assert_true(len(hist) == 256, "default cap not held: " + String(len(hist)))
    assert_true(hist[0] == "f44", "default-cap drop not aligned")


def main() raises:
    test_approval_put_bounds_the_table()
    test_approval_shrink_prefers_terminal_entries()
    test_terminal_entry_stays_readable_until_evicted()
    test_scan_semantics_ignore_terminal_entries()
    test_sse_history_capped_by_config()
    test_sse_history_default_cap()
    print("test_agent_state_cell: PASS")
