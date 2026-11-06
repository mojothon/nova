"""Mojo agent state cell: the process-wide store behind the ``/agent`` handlers.

History is the point of this file.  The state used to be **two Python
dicts** parked on ``sys`` (``_nova_agent`` for config + SSE, ``_nova_agent_
approvals`` for the approval table), reached through lambdas compiled on
the fly: every config read, every approval lookup and every SSE publish
crossed the CPython bridge, and none of it could run without the GIL.

It is now one Mojo cell, anchored by *address* on ``sys`` — the same
pattern :mod:`nova.observability.registry` established for metrics:

* **There is exactly one agent store per process.**  ``agent_init`` writes
  it and every ``/agent`` handler reads it, so the cell is process-wide.
  Mojo has no module-level mutable variable, hence the address on ``sys``:
  read once per accessor call, never per field.
* **The cell is never freed** — like the ``sys`` slots before it, it lives
  as long as the process.

What is still Python, and why:

* ``on_pause`` is a user callback, ``peers``/``mcp_urls`` are constructor
  inputs, and the SSE subscriber queues are drained by the reactor — those
  stay ``PythonObject``, held *by* the cell rather than *in* a Python dict.
* The SQLite connection lives in ``objs['persist_conn']`` until the store
  layer itself moves to the FFI driver.
"""

from std.collections import Dict, List
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc
from std.python import Python, PythonObject


comptime _ADDR_SLOT = "_nova_agent_cell"
"""Name of the ``sys`` attribute holding the cell's address."""


# ── one approval ──────────────────────────────────────────────────────


struct ApprovalEntry(Copyable, ImplicitlyCopyable, Movable):
    """One paused tool call awaiting (or past) a human decision.

    The field set is fixed — it was a Python dict before, but every reader
    and writer agreed on the same seven keys, so they are fields now.
    ``field``/``set_field`` keep the *string-keyed* access the handlers
    were written against, so call sites did not have to change shape.
    """

    var message: String
    var tool_name: String
    var tool_args: String
    var tool_call_id: String
    var task_id: String
    var status: String
    """``pending`` / ``approved`` / ``rejected`` / ``completed`` / ``failed``."""

    var decided: String
    """``yes`` once a human answered; ``no`` while the gate is still open."""

    def __init__(out self, *, copy: Self):
        self.message = copy.message
        self.tool_name = copy.tool_name
        self.tool_args = copy.tool_args
        self.tool_call_id = copy.tool_call_id
        self.task_id = copy.task_id
        self.status = copy.status
        self.decided = copy.decided

    def __init__(out self):
        self.message = String("")
        self.tool_name = String("")
        self.tool_args = String("")
        self.tool_call_id = String("")
        self.task_id = String("")
        self.status = String("")
        self.decided = String("")

    def field(self, key: String) -> String:
        """Read *key*; unknown keys read as ``''`` (what ``dict.get`` did)."""
        if key == "message":
            return self.message
        if key == "tool_name":
            return self.tool_name
        if key == "tool_args":
            return self.tool_args
        if key == "tool_call_id":
            return self.tool_call_id
        if key == "task_id":
            return self.task_id
        if key == "status":
            return self.status
        if key == "decided":
            return self.decided
        return String("")

    def set_field(mut self, key: String, value: String):
        """Write *key*; unknown keys are ignored, as ``__setitem__`` grew them."""
        if key == "message":
            self.message = value
        elif key == "tool_name":
            self.tool_name = value
        elif key == "tool_args":
            self.tool_args = value
        elif key == "tool_call_id":
            self.tool_call_id = value
        elif key == "task_id":
            self.task_id = value
        elif key == "status":
            self.status = value
        elif key == "decided":
            self.decided = value


def _approval_in_flight(entry: ApprovalEntry) -> Bool:
    """True while *entry* still occupies the in-flight set (pending/approved)."""
    return entry.status == "pending" or entry.status == "approved"


def _approval_tool_credit(entry: ApprovalEntry) -> Bool:
    """True while *entry* still grants its tool (decided=yes, approved)."""
    return entry.decided == "yes" and entry.status == "approved"


# ── the cell ──────────────────────────────────────────────────────────


struct AgentStateCell(Movable):
    """The process-wide agent store.

    ``approval_order`` exists because the store it replaces was a Python
    dict, which preserves insertion order; approval ids are minted in
    sequence and the HITL tests read them back in that order.
    """

    var cfg: Dict[String, String]
    """Text/int config: ``llm_url``, ``model``, ``db_path`` and friends."""

    var objs: Dict[String, PythonObject]
    """The things that are genuinely Python: callbacks, peers, the connection."""

    var approvals: Dict[String, ApprovalEntry]
    var approval_order: List[String]

    var approval_by_message: Dict[String, String]
    """Direct addressing: message → an in-flight (pending/approved) entry id.

    Maintained by :meth:`approval_put` / :meth:`approval_set_field` and
    rebuilt wholesale by ``_approval_shrink``.  A lookup that misses or
    hits a stale id falls back to the original scan, so a maintenance bug
    can cost a scan — never a wrong answer.
    """

    var approved_by_tool: Dict[String, String]
    """Direct addressing: tool_name → an approved (decided=yes) entry id.

    Same maintenance and same fallback contract as
    :attr:`approval_by_message`.  The HITL gate is an *authorization*
    decision, so an index hit is always re-verified against the entry
    before the gate opens; the scan remains the oracle.
    """

    var sse_history: List[String]
    """Published SSE frames, replayed to each new subscriber."""

    var subscribers: List[PythonObject]
    """Live subscriber dicts — still Python, drained by the reactor."""

    def __init__(out self):
        self.cfg = Dict[String, String]()
        self.objs = Dict[String, PythonObject]()
        self.approvals = Dict[String, ApprovalEntry]()
        self.approval_order = List[String]()
        self.approval_by_message = Dict[String, String]()
        self.approved_by_tool = Dict[String, String]()
        self.sse_history = List[String]()
        self.subscribers = List[PythonObject]()

    # ── config ────────────────────────────────────────────────────

    def cfg_get(self, key: String) -> String:
        """Read a config value; missing keys read as ``''``."""
        try:
            return self.cfg[key]
        except:
            return String("")

    def cfg_set(mut self, key: String, value: String):
        self.cfg[key] = value

    def cfg_int(self, key: String, default: Int) -> Int:
        """Read a config value as an integer, falling back to *default*."""
        var raw = self.cfg_get(key)
        if raw == "":
            return default
        var out = 0
        var sign = 1
        var i = 0
        var b = raw.as_bytes()
        if len(b) > 0 and (b[0] == 45 or b[0] == 43):
            if b[0] == 45:
                sign = -1
            i = 1
        var digits = 0
        while i < len(b) and b[i] >= 48 and b[i] <= 57:
            out = out * 10 + Int(b[i]) - 48
            i += 1
            digits += 1
        if digits == 0:
            return default
        return sign * out

    def has_cfg(self, key: String) -> Bool:
        """Whether *key* is set (``llm_url`` marks the agent configured)."""
        try:
            _ = self.cfg[key]
            return True
        except:
            return False

    # ── Python objects ────────────────────────────────────────────

    def obj_get(self, key: String) raises -> PythonObject:
        """Read a Python-valued slot, or ``None`` when unset."""
        try:
            return self.objs[key].copy()
        except:
            return PythonObject(None)

    def obj_set(mut self, key: String, value: PythonObject):
        self.objs[key] = value

    # ── approvals ─────────────────────────────────────────────────

    def approval_has(self, approval_id: String) -> Bool:
        """Whether *approval_id* is in the table."""
        try:
            _ = self.approvals[approval_id]
            return True
        except:
            return False

    def approval_put(mut self, approval_id: String, entry: ApprovalEntry):
        """Insert or replace *approval_id*, remembering insertion order.

        The table is **bounded** (``approval_table_max`` in :attr:`cfg`,
        default 128): inserting past the cap first drops the oldest
        *terminal* entries — ``rejected`` / ``completed`` / ``failed``
        are dead state that no scan or decision path can act on. Only
        when every entry is still in flight are pending entries dropped,
        oldest first. Terminal entries therefore stay readable (``GET
        /agent/{id}`` reporting ``completed`` keeps working) until the
        table genuinely needs the room.

        Also maintains the two direct-addressing indexes (message / tool
        → entry id); ``_approval_shrink`` rebuilds them wholesale when it
        fires, and the tail of this method re-registers the new entry —
        which ``_approval_shrink`` cannot see yet, because it runs before
        the map write.
        """
        var existed = self.approval_has(approval_id)
        var old_credit = False
        if existed:
            try:
                old_credit = _approval_tool_credit(self.approvals[approval_id])
            except:
                pass
        if not existed:
            self.approval_order.append(approval_id)
            self._approval_shrink()
        self.approvals[approval_id] = entry
        # Register in the message index, keeping the *earliest* in-flight
        # id per message (never overwrite an existing key).
        if _approval_in_flight(entry):
            var known = False
            try:
                _ = self.approval_by_message[entry.message]
                known = True
            except:
                pass
            if not known:
                self.approval_by_message[entry.message] = approval_id
        # Register in the tool index, keeping any credited id (never
        # overwrite — existence is all the gate needs).
        var new_credit = _approval_tool_credit(entry)
        if new_credit:
            var known_tool = False
            try:
                _ = self.approved_by_tool[entry.tool_name]
                known_tool = True
            except:
                pass
            if not known_tool:
                self.approved_by_tool[entry.tool_name] = approval_id
        elif old_credit:
            # Replace turned a credited entry into a non-credited one and
            # this id may be the indexed one — re-point or drop.
            self._approval_repoint_tool(entry.tool_name, approval_id)

    def _approval_shrink(mut self):
        """Enforce the approval-table cap (see :meth:`approval_put`).

        Rebuilds rather than pops in place: ``Dict.pop`` / ``List.pop``
        are ``raises`` in Mojo 1.2, and this runs inside ``approval_put``
        which must stay infallible. It only executes while the table is
        over the cap, so the O(n) rebuild is amortised across inserts.
        """
        var cap = self.cfg_int("approval_table_max", 128)
        if cap < 1:
            return
        if len(self.approval_order) <= cap:
            return
        # Pass 1: drop the oldest terminal entries.
        var excess = len(self.approval_order) - cap
        var kept = List[String]()
        for i in range(len(self.approval_order)):
            var aid = self.approval_order[i]
            var terminal = False
            try:
                var entry = self.approvals[aid]
                terminal = (
                    entry.status == "rejected"
                    or entry.status == "completed"
                    or entry.status == "failed"
                )
            except:
                pass
            if terminal and excess > 0:
                excess -= 1
                continue
            kept.append(aid)
        self.approval_order = kept^
        # Pass 2: still over cap (everything in flight) — oldest wins.
        var drop = len(self.approval_order) - cap
        if drop > 0:
            var trimmed = List[String]()
            for i in range(len(self.approval_order)):
                if i >= drop:
                    trimmed.append(self.approval_order[i])
            self.approval_order = trimmed^
        # Rebuild the map to hold exactly the surviving ids.
        var survivors = Dict[String, ApprovalEntry]()
        for i in range(len(self.approval_order)):
            var aid = self.approval_order[i]
            try:
                survivors[aid] = self.approvals[aid]
            except:
                pass
        self.approvals = survivors^
        self._approval_rebuild_indexes()

    def _approval_rebuild_indexes(mut self):
        """Recompute both direct-addressing indexes from the table.

        Walks ``approval_order`` (insertion order), so the message index
        keeps its "earliest in-flight" contract.  Runs from
        ``_approval_shrink`` and ``reset``-adjacent rebuilds only — the
        per-write maintenance lives in ``approval_put`` /
        ``approval_set_field``.
        """
        self.approval_by_message = Dict[String, String]()
        self.approved_by_tool = Dict[String, String]()
        for i in range(len(self.approval_order)):
            var aid = self.approval_order[i]
            var e_ok = False
            var e = ApprovalEntry()
            try:
                e = self.approvals[aid]
                e_ok = True
            except:
                pass
            if not e_ok:
                continue
            if _approval_in_flight(e):
                var known = False
                try:
                    _ = self.approval_by_message[e.message]
                    known = True
                except:
                    pass
                if not known:
                    self.approval_by_message[e.message] = aid
            if _approval_tool_credit(e):
                var known_tool = False
                try:
                    _ = self.approved_by_tool[e.tool_name]
                    known_tool = True
                except:
                    pass
                if not known_tool:
                    self.approved_by_tool[e.tool_name] = aid

    def _approval_repoint_message(mut self, message: String, removed_id: String):
        """Re-point the message index after *removed_id* left the in-flight set.

        Finds the next in-flight entry with *message* in insertion order —
        exactly where the old scan would land — or drops the key.  No-op
        unless *removed_id* is the currently indexed id.  Non-raising so
        ``approval_put`` can call it: every fallible operation (subscript
        reads, ``Dict.pop``) sits inside its own ``try``.
        """
        var indexed = String("")
        var have_key = False
        try:
            indexed = self.approval_by_message[message]
            have_key = True
        except:
            pass
        if not have_key or indexed != removed_id:
            return
        for i in range(len(self.approval_order)):
            var aid = self.approval_order[i]
            var e_ok = False
            var e = ApprovalEntry()
            try:
                e = self.approvals[aid]
                e_ok = True
            except:
                pass
            if e_ok and e.message == message and _approval_in_flight(e):
                self.approval_by_message[message] = aid
                return
        try:
            _ = self.approval_by_message.pop(message)
        except:
            pass

    def _approval_repoint_tool(mut self, tool_name: String, removed_id: String):
        """Re-point the tool index after *removed_id* lost its credit.

        Non-raising; same fallible-inside-``try`` shape as
        :meth:`_approval_repoint_message`.
        """
        var indexed = String("")
        var have_key = False
        try:
            indexed = self.approved_by_tool[tool_name]
            have_key = True
        except:
            pass
        if not have_key or indexed != removed_id:
            return
        for i in range(len(self.approval_order)):
            var aid = self.approval_order[i]
            var e_ok = False
            var e = ApprovalEntry()
            try:
                e = self.approvals[aid]
                e_ok = True
            except:
                pass
            if e_ok and _approval_tool_credit(e) and e.tool_name == tool_name:
                self.approved_by_tool[tool_name] = aid
                return
        try:
            _ = self.approved_by_tool.pop(tool_name)
        except:
            pass

    def approval_field(self, approval_id: String, key: String) -> String:
        """Read one field of *approval_id*; absent ids read as ``''``."""
        try:
            return self.approvals[approval_id].field(key)
        except:
            return String("")

    def approval_set_field(mut self, approval_id: String, key: String, value: String) raises:
        """Write one field of *approval_id*.

        Field writes move entries between the states the indexes track
        (in-flight ⇄ terminal, credited ⇄ not), so both indexes are
        re-pointed here — the approve/complete/reject HTTP handlers all
        come through this method.
        """
        if not self.approval_has(approval_id):
            return
        var entry = self.approvals[approval_id]
        var old_inflight = _approval_in_flight(entry)
        var old_credit = _approval_tool_credit(entry)
        var old_message = entry.message
        var old_tool = entry.tool_name
        entry.set_field(key, value)
        var new_inflight = _approval_in_flight(entry)
        var new_credit = _approval_tool_credit(entry)
        self.approvals[approval_id] = entry
        # Message index: left the in-flight set → re-point or drop; entered
        # it → register unless an earlier in-flight entry already holds the
        # key (earliest wins, matching the old scan's insertion order).
        if old_inflight and not new_inflight:
            self._approval_repoint_message(old_message, approval_id)
        elif new_inflight and not old_inflight:
            var known = False
            try:
                _ = self.approval_by_message[entry.message]
                known = True
            except:
                pass
            if not known:
                self.approval_by_message[entry.message] = approval_id
        # Tool index: mirror of the message maintenance.
        if old_credit and not new_credit:
            self._approval_repoint_tool(old_tool, approval_id)
        elif new_credit and not old_credit:
            var known_tool = False
            try:
                _ = self.approved_by_tool[entry.tool_name]
                known_tool = True
            except:
                pass
            if not known_tool:
                self.approved_by_tool[entry.tool_name] = approval_id

    def approval_id_for_message(self, message: String) raises -> String:
        """Id of the *in-flight* approval carrying *message*, else ``''``.

        Only ``pending``/``approved`` entries count: an entry in a terminal
        state belongs to an earlier run of the same message and must not
        block a fresh one.

        O(1) on the message index; a miss or a stale hit falls back to the
        original insertion-order scan, so index maintenance can cost time
        but never a different answer.
        """
        try:
            var aid = self.approval_by_message[message]
            if self.approval_has(aid):
                var entry = self.approvals[aid]
                if _approval_in_flight(entry):
                    return aid
        except:
            pass
        for i in range(len(self.approval_order)):
            var aid = self.approval_order[i]
            if not self.approval_has(aid):
                continue
            var entry = self.approvals[aid]
            if entry.message != message:
                continue
            if entry.status == "pending" or entry.status == "approved":
                return aid
        return String("")

    def tool_approved(self, tool_name: String) raises -> Bool:
        """The HITL gate: has *tool_name* been approved for this run?

        This is what used to be a Python closure captured over the store
        dict and called once per tool call — the hottest Python call in
        the agent loop.  It is a Mojo scan now, and an O(1) index check on
        the hot path.  Because this is an *authorization* decision, an
        index hit is re-verified against the entry itself before the gate
        opens, and any doubt falls back to the scan — the index can make
        the gate slower, never wider.
        """
        try:
            var aid = self.approved_by_tool[tool_name]
            if self.approval_has(aid):
                var entry = self.approvals[aid]
                if _approval_tool_credit(entry):
                    return True
        except:
            pass
        for i in range(len(self.approval_order)):
            var aid = self.approval_order[i]
            if not self.approval_has(aid):
                continue
            var entry = self.approvals[aid]
            if entry.decided == "yes" and entry.status == "approved":
                if entry.tool_name == tool_name:
                    return True
        return False

    # ── SSE ───────────────────────────────────────────────────────

    def sse_append(mut self, frame: String) raises:
        """Record *frame* in the replay history (bounded).

        The cap is ``sse_history_max`` in :attr:`cfg` (default 256);
        once over it the *oldest* frames drop, so a long-lived agent
        process cannot grow the history without bound. With persistence
        on, subscribers replay from the SQLite log (the durable source
        of truth), so the cap only trims the best-effort in-memory
        replay window — an event lost here is still in the database.

        ``raises`` only because ``List.pop`` is; the pop below can never
        actually fail (the loop condition guarantees a non-empty list).
        """
        self.sse_history.append(frame)
        var cap = self.cfg_int("sse_history_max", 256)
        while len(self.sse_history) > cap:
            _ = self.sse_history.pop(0)

    def sse_clear(mut self):
        """Drop every frame and every subscriber, leaving config alone."""
        self.sse_history = List[String]()
        self.subscribers = List[PythonObject]()

    def sse_history_slice(self) -> List[String]:
        """Every published frame, in publication order."""
        var out = List[String]()
        for i in range(len(self.sse_history)):
            out.append(self.sse_history[i])
        return out^

    def reset(mut self):
        """Drop every approval, config value and frame (tests do this)."""
        self.cfg = Dict[String, String]()
        self.objs = Dict[String, PythonObject]()
        self.approvals = Dict[String, ApprovalEntry]()
        self.approval_order = List[String]()
        self.approval_by_message = Dict[String, String]()
        self.approved_by_tool = Dict[String, String]()
        self.sse_history = List[String]()
        self.subscribers = List[PythonObject]()


# ── the approval gate the engine calls ─────────────────────────────────


struct ApprovalGate(Copyable, Movable):
    """The ``agent.approval`` callable, in Mojo.

    It used to be a Python lambda closing over the store dict; now it is a
    cell pointer plus a Mojo call, so the engine's per-tool-call gate no
    longer touches CPython.
    """

    var cell: Pointer[AgentStateCell, MutUntrackedOrigin]
    """Never null — a Mojo ``Pointer`` cannot model absence."""

    var gated: Bool
    """False until ``_install_approval`` arms it; an unarmed gate is not
    consulted, so a custom ``agent.approval`` callback still wins."""

    def __init__(
        out self, cell: Pointer[AgentStateCell, MutUntrackedOrigin], gated: Bool
    ):
        self.cell = cell
        self.gated = gated

    def decide(self, tool_name: String) raises -> String:
        """``'approve'`` or ``'wait'`` — the same two answers as before.

        An agent that was never gated (``require_approval`` off, the
        default) approves everything, exactly as the old ``lambda name,
        args, cid: 'approve'`` did.
        """
        if self.cell[].cfg_get("require_approval") != "1":
            return String("approve")
        if self.cell[].tool_approved(tool_name):
            return String("approve")
        return String("wait")


# ── where the cell lives ──────────────────────────────────────────────


def agent_state_alloc() -> Pointer[AgentStateCell, MutUntrackedOrigin]:
    """Heap cell holding a fresh store (never freed: process lifetime)."""
    var cell = unsafe_alloc[AgentStateCell](1)
    cell.unsafe_write(AgentStateCell())
    return cell


def agent_state_global() raises -> Pointer[AgentStateCell, MutUntrackedOrigin]:
    """The process-wide agent store.

    One cell per process, found through its address on ``sys``.  This is
    the only place in the agent state path that touches Python.
    """
    var slot = String(_ADDR_SLOT)
    var sys = Python.import_module("sys")
    var b = Python.import_module("builtins")
    var slot_obj = PythonObject(slot)
    var have = Int(py=Python.int(b.hasattr(sys, slot_obj)))
    if have == 0:
        var cell = agent_state_alloc()
        _ = b.setattr(sys, slot_obj, Python.int(Int(cell)))
        return cell
    var address = b.getattr(sys, slot_obj)
    return Pointer[AgentStateCell, MutUntrackedOrigin](
        unsafe_from_address=Int(py=address)
    )


def agent_state_reset() raises:
    """Drop the whole store in place — tests call this between cases."""
    agent_state_global()[].reset()
