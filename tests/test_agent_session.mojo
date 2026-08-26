"""P2 ⑪ — Session history + token-budget compaction + SQLite persistence."""

from std.python import Python, PythonObject

from nova.agent.session import AgentSession
from nova.agent.store import (
    AgentPersistence,
    persist_save_session,
    persist_load_session,
    persist_list_sessions,
    persist_delete_session,
)


def _assert_true(condition: Bool, msg: String) raises:
    if not condition:
        raise Error("assertion failed: " + msg)


def _fill_session() raises -> AgentSession:
    """A session whose history far exceeds a small budget."""
    var s = AgentSession(session_id="s-compact", token_budget=400, keep_recent=4)
    s.add_system("You are nova, a helpful agent.")
    # small body: 8 turns of ~40 chars (~10 tokens each) → 7 msgs ≈ 75 tokens
    var body = String("")
    for i in range(8):
        body += "turn " + String(i) + ": lorem ipsum dolor sit amet. "
    s.add_user(body)
    s.add_assistant(body)
    s.add_user(body)
    s.add_assistant(body)
    s.add_user(body)
    s.add_assistant(body)
    return s^


def test_session_build() raises:
    var s = AgentSession(session_id="s-1")
    s.add_user("hi")
    s.add_assistant("hello!")
    _assert_true(s.size() == 2, "two messages")
    var js = s.messages_json()
    _assert_true("\"role\"" in js and "\"content\"" in js, "JSON has role+content")
    var s2 = AgentSession.from_json("s-1", js)
    _assert_true(s2.size() == 2, "from_json restores size")
    _assert_true(s2.estimate_tokens() > 0, "estimate_tokens positive")


def test_compact_folds() raises:
    var s = _fill_session()
    var before = s.size()
    _assert_true(before == 7, "7 messages before compaction")
    _assert_true(s.over_budget(), "over budget before compact")
    var folded = s.compact()
    _assert_true(folded, "compact returns True when folded")
    var after = s.size()
    # 1 system + 1 summary + keep_recent(4) = 6
    _assert_true(after == 6, "folded to system+summary+tail, got " + String(after))
    var js = s.messages_json()
    _assert_true("[compacted" in js, "summary marks compaction")
    # tail preserved (newest messages carry the largest turn index)
    _assert_true("turn 7" in js, "newest message kept verbatim")
    # repeat compaction is idempotent (no longer over budget)
    var folded2 = s.compact()
    _assert_true(not folded2, "second compact no-op when under budget")


def test_session_persistence() raises:
    var tmp = String(Python.evaluate("lambda: __import__('tempfile').mktemp(suffix='.db')")())
    var p = AgentPersistence(tmp)
    var s = AgentSession(session_id="s-persist", token_budget=1024)
    s.add_user("persist me")
    s.add_assistant("done")
    var created = String(
        Python.evaluate("lambda: __import__('datetime').datetime.now().isoformat()")()
    )
    persist_save_session(
        p.conn, s.session_id, s.title, s.messages_json(), s.token_budget, created
    )
    var loaded = persist_load_session(p.conn, "s-persist")
    var sid = String(Python.evaluate("lambda d: d['session_id']")(loaded))
    _assert_true(sid == "s-persist", "load returns session_id")
    var msgs = String(Python.evaluate("lambda d: d['messages']")(loaded))
    _assert_true("\"persist me\"" in msgs, "history persisted")
    # update path: save again with a new message
    var s2 = AgentSession.from_json("s-persist", msgs)
    s2.add_user("second turn")
    persist_save_session(
        p.conn, s2.session_id, s2.title, s2.messages_json(), s2.token_budget, created
    )
    var loaded2 = persist_load_session(p.conn, "s-persist")
    var msgs2 = String(Python.evaluate("lambda d: d['messages']")(loaded2))
    _assert_true("\"second turn\"" in msgs2, "upsert replaces history")
    var all = persist_list_sessions(p.conn, 10)
    var count = Int(py=len(all))
    _assert_true(count == 1, "list_sessions sees the session")
    persist_delete_session(p.conn, "s-persist")
    var gone = persist_load_session(p.conn, "s-persist")
    var is_none = Int(py=Python.evaluate("lambda o: int(o is None)")(gone))
    _assert_true(is_none == 1, "delete removes session")
    p.close()


def main() raises:
    test_session_build()
    test_compact_folds()
    test_session_persistence()
    print("ALL PASS")
