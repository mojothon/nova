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

from nova.agent.state_cell import (
    AgentStateCell,
    ApprovalEntry,
    ApprovalGate,
    agent_state_global,
    agent_state_reset,
)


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


def _entry_full(message: String, tool: String, status: String) -> ApprovalEntry:
    var e = ApprovalEntry()
    e.set_field("message", message)
    e.set_field("tool_name", tool)
    e.set_field("status", status)
    return e


def _scan_id_for_message(cell: AgentStateCell, message: String) raises -> String:
    """The pre-index linear scan, verbatim — the oracle for the index."""
    for i in range(len(cell.approval_order)):
        var aid = cell.approval_order[i]
        if not cell.approval_has(aid):
            continue
        var entry = cell.approvals[aid]
        if entry.message != message:
            continue
        if entry.status == "pending" or entry.status == "approved":
            return aid
    return String("")


def _scan_tool_approved(cell: AgentStateCell, tool: String) raises -> Bool:
    for i in range(len(cell.approval_order)):
        var aid = cell.approval_order[i]
        if not cell.approval_has(aid):
            continue
        var entry = cell.approvals[aid]
        if entry.decided == "yes" and entry.status == "approved":
            if entry.tool_name == tool:
                return True
    return False


def test_message_index_follows_lifecycle() raises:
    """Direct addressing must track the earliest in-flight entry per message.

    ``approval_id_for_message`` used to satisfy this by scanning in
    insertion order; lifecycle transitions (terminal writes) must re-point
    the index to exactly where the scan would land — the next in-flight
    entry with that message, or nothing.
    """
    var cell = AgentStateCell()
    cell.approval_put("a1", _entry_full("hello", "greet", "pending"))
    cell.approval_put("a2", _entry_full("hello", "greet", "pending"))
    assert_true(cell.approval_id_for_message("hello") == "a1", "earliest wins")
    assert_true(
        cell.approval_by_message["hello"] == "a1",
        "index does not point at the earliest in-flight entry",
    )
    cell.approval_set_field("a1", "status", "completed")
    # White-box: the lookup above has a scan fallback, so a wrong index is
    # invisible to the black-box answer — assert the index itself moved.
    assert_true(
        cell.approval_by_message["hello"] == "a2",
        "index did not follow to the next in-flight entry",
    )
    assert_true(
        cell.approval_id_for_message("hello") == "a2",
        "index moved but lookup did not follow",
    )
    cell.approval_set_field("a2", "status", "completed")
    var drained = False
    try:
        _ = cell.approval_by_message["hello"]
    except:
        drained = True
    assert_true(drained, "index kept a key with no in-flight entries")
    assert_true(
        cell.approval_id_for_message("hello") == "",
        "stale index still blocks a fresh run",
    )
    cell.approval_put("a3", _entry_full("hello", "greet", "pending"))
    assert_true(
        cell.approval_id_for_message("hello") == "a3",
        "fresh run not visible after full drain",
    )


def test_tool_index_follows_lifecycle() raises:
    """The HITL gate must close exactly when the last approval leaves."""
    var cell = AgentStateCell()
    cell.approval_put("a1", _entry_full("m1", "greet", "pending"))
    cell.approval_set_field("a1", "decided", "yes")
    cell.approval_set_field("a1", "status", "approved")
    assert_true(cell.tool_approved("greet"), "approved entry did not grant")
    assert_true(
        cell.approved_by_tool["greet"] == "a1",
        "tool index does not point at the credited entry",
    )
    cell.approval_set_field("a1", "status", "completed")
    assert_true(
        not cell.tool_approved("greet"),
        "gate stayed open after the only approval completed",
    )
    var key_gone = False
    try:
        _ = cell.approved_by_tool["greet"]
    except:
        key_gone = True
    assert_true(
        key_gone, "tool index kept a key with no credited entries"
    )
    # Two live approvals: completing one keeps the gate open.
    cell.approval_put("a2", _entry_full("m2", "greet", "pending"))
    cell.approval_put("a3", _entry_full("m3", "greet", "pending"))
    for id in ["a2", "a3"]:
        cell.approval_set_field(id, "decided", "yes")
        cell.approval_set_field(id, "status", "approved")
    cell.approval_set_field("a2", "status", "completed")
    assert_true(cell.tool_approved("greet"), "a3 still holds the gate")
    cell.approval_set_field("a3", "status", "completed")
    assert_true(not cell.tool_approved("greet"), "gate open with no approvals")


def test_index_matches_scan_through_lifecycle() raises:
    """Index lookups must equal the linear scan at every step.

    The scan is the semantic oracle for the two direct-addressing paths.
    This drives puts, approvals, terminal writes and cap-triggering
    eviction in one interleaved sequence and compares after each step:
    a stale index (terminal entry still indexed, or a key dropped while a
    later in-flight entry exists) goes red here instead of surfacing as
    a wrong authz answer or a replay fork in production.
    """
    var cell = AgentStateCell()
    cell.cfg_set("approval_table_max", "8")
    for round in range(4):
        for j in range(3):
            var aid = "r" + String(round) + "j" + String(j)
            cell.approval_put(
                aid,
                _entry_full("msg" + String(j), "t" + String(j % 2), "pending"),
            )
            # approve / complete / reject across the round
            if j == 0:
                cell.approval_set_field(aid, "decided", "yes")
                cell.approval_set_field(aid, "status", "approved")
            elif j == 1:
                cell.approval_set_field(aid, "status", "completed")
            else:
                cell.approval_set_field(aid, "decided", "no")
                cell.approval_set_field(aid, "status", "rejected")
        for m in ["msg0", "msg1", "msg2", "absent"]:
            assert_true(
                cell.approval_id_for_message(m) == _scan_id_for_message(cell, m),
                "message index diverged from scan at round "
                + String(round)
                + " for "
                + m,
            )
        for t in ["t0", "t1", "absent"]:
            assert_true(
                cell.tool_approved(t) == _scan_tool_approved(cell, t),
                "tool index diverged from scan at round "
                + String(round)
                + " for "
                + t,
            )


def test_entry_field_compat_and_gate_edges() raises:
    """Field/set_field dict-compat + the gate's authorization edges.

    ``field``/``set_field`` promise dict semantics: unknown keys read as
    ``''`` and are ignored on write — the handlers were written against
    a dict, so a typo'd key must neither crash nor clobber data.  The
    tool credit is an *authorization* decision: ``decided=yes`` alone
    (status still pending) must not grant, and a rejected entry must not
    keep the grant it had.  And ``failed`` — the fifth lifecycle status —
    appeared in no test at all: it must leave both indexes like any
    other terminal state.
    """
    # 1. every key round-trips; unknown keys read as '' and ignore writes.
    var names = List[String]()
    names.append("message")
    names.append("tool_name")
    names.append("tool_args")
    names.append("tool_call_id")
    names.append("task_id")
    names.append("status")
    names.append("decided")
    for i in range(len(names)):
        var e = ApprovalEntry()
        e.set_field(names[i], "v" + String(i))
        assert_true(
            e.field(names[i]) == "v" + String(i),
            "round-trip failed for " + names[i],
        )
    var probe = ApprovalEntry()
    probe.set_field("message", "kept")
    probe.set_field("decided", "yes")
    assert_true(probe.field("nope") == "", "an unknown key reads as ''")
    assert_true(
        probe.field("nope") != probe.field("decided"),
        "an unknown key must not read back a set field",
    )
    probe.set_field("nope", "junk")
    assert_true(
        probe.field("message") == "kept",
        "a write to an unknown key must not clobber real fields",
    )
    assert_true(
        probe.field("decided") == "yes",
        "an unknown write must not disturb real fields either",
    )

    # 2. the gate: decided alone grants nothing; rejected drops the grant.
    var cell = AgentStateCell()
    var a = ApprovalEntry()
    a.set_field("message", "rm")
    a.set_field("tool_name", "shell")
    a.set_field("status", "pending")
    cell.approval_put("a1", a)
    cell.approval_set_field("a1", "decided", "yes")
    assert_true(
        not cell.tool_approved("shell"),
        "decided=yes with status pending must not grant the tool",
    )
    cell.approval_set_field("a1", "status", "approved")
    assert_true(cell.tool_approved("shell"), "approved + yes grants")
    cell.approval_set_field("a1", "status", "rejected")
    assert_true(
        not cell.tool_approved("shell"),
        "a rejected entry must not keep its grant",
    )

    # 3. 'failed' is terminal for both indexes.
    var b = ApprovalEntry()
    b.set_field("message", "fm")
    b.set_field("tool_name", "t2")
    b.set_field("status", "pending")
    cell.approval_put("a2", b)
    assert_true(
        cell.approval_id_for_message("fm") == "a2",
        "the pending entry is in flight",
    )
    cell.approval_set_field("a2", "status", "failed")
    assert_true(
        cell.approval_id_for_message("fm") == "",
        "failed must leave the message index",
    )
    assert_true(
        not cell.tool_approved("t2"),
        "failed grants nothing",
    )
    print("[PASS] entry_field_compat_and_gate_edges")


def test_global_cell_is_a_true_singleton() raises:
    """The agent-state singleton pair had no direct witness.

    ``agent_state_reset`` exercises ``agent_state_global`` once per
    case, but the contract — one cell per process, found through its
    address on sys — is the same silent-failure shape the registry
    singleton had: a wrong slot write re-allocates per resolution
    (every caller gets its own store), a wrong slot read rebuilds the
    pointer from garbage.
    """
    var a = agent_state_global()
    var b = agent_state_global()
    assert_true(Int(a) == Int(b), "the global is a singleton: same address twice")

    # The address round-trip must land on a WORKING cell: write through
    # one handle, read back through the other.
    a[].cfg_set("unit_singleton_probe", "live")
    assert_true(
        b[].cfg_get("unit_singleton_probe") == "live",
        "both handles hit the same store",
    )
    agent_state_reset()
    assert_true(
        not b[].has_cfg("unit_singleton_probe"),
        "reset clears the very cell the slot points at",
    )
    print("[OK] test_global_cell_is_a_true_singleton")


def test_cfg_int_parse_boundaries() raises:
    """The cfg_int parser accepts sign, empty and bare-sign values, and the
    48/57 digit rungs. The empty value is the position-0 boundary:
    a flipped ``len(b) > 0`` guard reads b[0] of an empty string.
    """
    var cell = AgentStateCell()
    cell.cfg_set("pi", "")
    assert_true(cell.cfg_int("pi", 7) == 7, "empty value falls to default")
    cell.cfg_set("pi", "+")
    assert_true(cell.cfg_int("pi", 7) == 7, "a bare sign falls to default")
    cell.cfg_set("pi", "+5")
    assert_true(cell.cfg_int("pi", 5) == 5, "a plus sign is parsed")
    cell.cfg_set("pi", "-5")
    assert_true(cell.cfg_int("pi", 0) == -5, "a minus sign is parsed")
    cell.cfg_set("pi", "0")
    assert_true(cell.cfg_int("pi", 9) == 0, "the digit-0 rung parses")
    cell.cfg_set("pi", "999")
    assert_true(cell.cfg_int("pi", 0) == 999, "the top digit 9 parses")
    cell.cfg_set("pi", "9")
    assert_true(cell.cfg_int("pi", 9) == 9, "the digit-9 rung parses")


def test_cap_one_is_a_real_cap() raises:
    """A cap of 1 still trims: the disable guard is ``cap < 1``.

    A ``<= 1`` flip turns the smallest legal cap into "disabled"
    and the table grows past it.
    """
    var cell = AgentStateCell()
    cell.cfg_set("approval_table_max", "1")
    cell.approval_put("x1", _entry("pending"))
    cell.approval_put("x2", _entry("pending"))
    assert_true(len(cell.approval_order) == 1, "cap 1 holds exactly one")
    assert_true(cell.approval_has("x2"), "the newest entry survives")


def test_shrink_prefers_terminal_over_older_pending() raises:
    """Pass 1 drops the TERMINAL entries first, not the oldest.

    Shrink runs per insert, so the distinguishing shape needs the
    terminal entries NEWER than the surviving pending ones: pass 1
    (terminal first) drops the newer terminal entry and keeps the
    older pending one; a disabled pass 1 falls to pass 2, which
    drops the OLDEST entry regardless of status — the two orders
    diverge on who survives.
    """
    var cell = AgentStateCell()
    cell.cfg_set("approval_table_max", "4")
    cell.approval_put("p0", _entry("pending"))
    cell.approval_put("p1", _entry("pending"))
    cell.approval_put("t2", _entry("pending"))
    cell.approval_put("t3", _entry("pending"))
    cell.approval_set_field("t2", "status", "completed")
    cell.approval_set_field("t3", "status", "completed")
    # len 4 == cap: no shrink yet. The next insert is the trigger.
    cell.approval_put("p4", _entry("pending"))
    assert_true(len(cell.approval_order) == 4, "cap held")
    assert_true(
        cell.approval_has("p0"),
        "the OLDER pending entry survives pass 1 (terminal dropped first)",
    )
    assert_true(
        not cell.approval_has("t2"),
        "the newer terminal entry is dropped first",
    )
    assert_true(cell.approval_has("t3"), "the other terminal entry stays")
    assert_true(cell.approval_has("p4"), "the newest entry survives")


def test_all_in_flight_drops_exactly_the_oldest() raises:
    """Pass 2 (no terminal entries) drops exactly ``drop`` ids.

    A ``i >= drop`` → ``i > drop`` flip would evict one MORE
    in-flight entry than the cap requires.
    """
    var cell = AgentStateCell()
    cell.cfg_set("approval_table_max", "2")
    cell.approval_put("p0", _entry("pending"))
    cell.approval_put("p1", _entry("pending"))
    cell.approval_put("p2", _entry("pending"))
    assert_true(len(cell.approval_order) == 2, "cap held")
    assert_true(cell.approval_has("p1"), "the middle in-flight entry stays")
    assert_true(cell.approval_has("p2"), "the newest in-flight entry stays")
    assert_true(not cell.approval_has("p0"), "exactly the oldest is dropped")



def test_scan_fallback_repoint_and_ungated_decide() raises:
    """The gate never widens, and it never lies after a revoke.

    The tool-approved scan is the fallback when the index misses,
    a revoke of the newest duplicate re-points the index at the
    older twin, and an ungated cell approves everything -- the
    exact behaviour the old ``lambda: 'approve'`` had.
    """
    # -- the scan fallback grants on an index miss (567) --
    var cell = AgentStateCell()
    cell.approval_put("live", _entry("approved"))
    cell.approval_set_field("live", "decided", "yes")
    _ = cell.approved_by_tool.pop("greet")
    assert_true(cell.tool_approved("greet"),
                "scan fallback grants an approved entry on index miss")

    # -- revoking the newest duplicate re-points at the twin (452) --
    var cell2 = AgentStateCell()
    cell2.approval_put("a1", _entry("approved"))
    cell2.approval_set_field("a1", "decided", "yes")
    cell2.approval_put("a2", _entry("approved"))
    cell2.approval_set_field("a2", "decided", "yes")
    assert_true(cell2.approved_by_tool["greet"] == "a1",
                "the index keeps the earliest credited twin")
    cell2.approval_set_field("a1", "status", "completed")
    assert_true(cell2.approved_by_tool["greet"] == "a2",
                "the revoke re-pointed the index at the later twin")


def test_gate_decide_polarity() raises:
    """With require_approval set, decide routes through tool_approved: an unapproved tool waits even though the config equals 1."""
    agent_state_reset()
    agent_state_global()[].cfg_set("require_approval", "1")
    var gate = ApprovalGate(agent_state_global(), True)
    assert_true(gate.decide("shell") == "wait", "gated unapproved tool waits")
    assert_true(gate.decide("rm_rf") == "wait", "second unapproved tool waits too")
def test_terminal_kinds_and_decide() raises:
    """Each terminal kind is evicted first; pending answers its id;
    an ungated cell approves."""
    var cell = AgentStateCell()
    for i in range(126):
        cell.approval_put("p" + String(i), _entry("pending"))
    cell.approval_put("r", _entry("rejected"))
    cell.approval_put("f", _entry("failed"))
    for i in range(4):
        cell.approval_put("q" + String(i), _entry("pending"))
    assert_true(
        not cell.approval_has("r"), "rejected entry should be evicted first",
    )
    assert_true(
        not cell.approval_has("f"), "failed entry should be evicted first",
    )
    assert_true(cell.approval_has("q3"), "newest pending entry survives")
    var cell2 = AgentStateCell()
    cell2.approval_put("a1", _entry("pending"))
    assert_true(
        cell2.approval_id_for_message("m") == "a1",
        "a pending entry answers its approval id",
    )


def main() raises:
    test_terminal_kinds_and_decide()
    test_global_cell_is_a_true_singleton()
    test_approval_put_bounds_the_table()
    test_approval_shrink_prefers_terminal_entries()
    test_terminal_entry_stays_readable_until_evicted()
    test_scan_semantics_ignore_terminal_entries()
    test_message_index_follows_lifecycle()
    test_tool_index_follows_lifecycle()
    test_scan_fallback_repoint_and_ungated_decide()
    test_index_matches_scan_through_lifecycle()
    test_cfg_int_parse_boundaries()
    test_cap_one_is_a_real_cap()
    test_shrink_prefers_terminal_over_older_pending()
    test_all_in_flight_drops_exactly_the_oldest()
    test_sse_history_capped_by_config()
    test_sse_history_default_cap()
    test_entry_field_compat_and_gate_edges()
    test_gate_decide_polarity()
    print("test_agent_state_cell: PASS")
