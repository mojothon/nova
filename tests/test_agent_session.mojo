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
    var s = AgentSession(
        session_id="s-compact", token_budget=400, keep_recent=4
    )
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
    _assert_true('"role"' in js and '"content"' in js, "JSON has role+content")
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
    _assert_true(
        after == 6, "folded to system+summary+tail, got " + String(after)
    )
    var js = s.messages_json()
    _assert_true("[compacted" in js, "summary marks compaction")
    # tail preserved (newest messages carry the largest turn index)
    _assert_true("turn 7" in js, "newest message kept verbatim")
    # repeat compaction is idempotent (no longer over budget)
    var folded2 = s.compact()
    _assert_true(not folded2, "second compact no-op when under budget")


def test_session_persistence() raises:
    var tmp = String(
        Python.evaluate("lambda: __import__('tempfile').mktemp(suffix='.db')")()
    )
    var p = AgentPersistence(tmp)
    var s = AgentSession(session_id="s-persist", token_budget=1024)
    s.add_user("persist me")
    s.add_assistant("done")
    var created = String(
        Python.evaluate(
            "lambda: __import__('datetime').datetime.now().isoformat()"
        )()
    )
    persist_save_session(
        p.conn,
        s.session_id,
        s.title,
        s.messages_json(),
        s.token_budget,
        created,
    )
    var loaded = persist_load_session(p.conn, "s-persist")
    var sid = String(Python.evaluate("lambda d: d['session_id']")(loaded))
    _assert_true(sid == "s-persist", "load returns session_id")
    var msgs = String(Python.evaluate("lambda d: d['messages']")(loaded))
    _assert_true('"persist me"' in msgs, "history persisted")
    # update path: save again with a new message
    var s2 = AgentSession.from_json("s-persist", msgs)
    s2.add_user("second turn")
    persist_save_session(
        p.conn,
        s2.session_id,
        s2.title,
        s2.messages_json(),
        s2.token_budget,
        created,
    )
    var loaded2 = persist_load_session(p.conn, "s-persist")
    var msgs2 = String(Python.evaluate("lambda d: d['messages']")(loaded2))
    _assert_true('"second turn"' in msgs2, "upsert replaces history")
    var all = persist_list_sessions(p.conn, 10)
    var count = Int(py=len(all))
    _assert_true(count == 1, "list_sessions sees the session")
    persist_delete_session(p.conn, "s-persist")
    var gone = persist_load_session(p.conn, "s-persist")
    var is_none = Int(py=Python.evaluate("lambda o: int(o is None)")(gone))
    _assert_true(is_none == 1, "delete removes session")
    p.close()


def test_compact_edges_budget_zero_short_and_title() raises:
    """Budget 0 is unlimited, a too-short history never folds, and the
    summary truncates at exactly 80 bytes.

    ``over_budget`` treats a non-positive budget as "no ceiling" —
    dropping that guard makes an unbudgeted session fold itself.  A
    history no longer than ``keep_recent + 1`` has nothing safe to
    fold: the guard removal folds *zero* messages yet still rewrites
    the history (it grows by a vacuous summary).  ``title`` defaults to
    the session id.  And the digest cuts at 80 bytes with an ellipsis —
    a short folded message must appear verbatim (no ellipsis), while a
    long one loses its tail.
    """
    # 1. Budget 0 (or negative) means unlimited: never over, never folds.
    var zero = AgentSession(session_id="s-zero", token_budget=0)
    zero.add_user("x")
    zero.add_assistant("y")
    _assert_true(
        not zero.over_budget(), "a zero budget is unlimited, not always-over"
    )
    _assert_true(not zero.compact(), "an unbudgeted session never folds")

    # 2. A history no longer than keep_recent + 1 does not fold.
    var short = AgentSession(
        session_id="s-short", token_budget=1, keep_recent=2
    )
    short.add_system("SYS")
    short.add_user("a")
    short.add_assistant("b")
    _assert_true(short.over_budget(), "the tiny budget is over")
    var before = short.size()
    _assert_true(
        not short.compact(), "3 messages with keep_recent 2 must not fold"
    )
    _assert_true(
        short.size() == before, "the refused fold leaves the history alone"
    )

    # 3. title defaults to the session id; an explicit title wins.
    var titled = AgentSession(session_id="s-t")
    _assert_true(titled.title == "s-t", "title defaults to the session id")
    var named = AgentSession(session_id="s-n", title="Named")
    _assert_true(named.title == "Named", "an explicit title is kept")

    # 4. The digest truncates at 80 bytes; short messages stay verbatim.
    var s = AgentSession(session_id="s-sum", token_budget=1, keep_recent=1)
    s.add_system("SYS")
    s.add_user("A" * 100 + "TAILMARK")
    # Exactly 80 bytes: the guard is strictly >, so an 80-byte message
    # is the largest one kept verbatim (a >= flip would ellipsize it).
    s.add_user("E" * 80)
    s.add_user("SHORTBUT")
    s.add_user("tail-msg")
    _assert_true(s.compact(), "the long history folds")
    _assert_true(s.size() == 3, "system + summary + 1 tail")
    var js = s.messages_json()
    _assert_true("TAILMARK" not in js, "the digest drops content past 80 bytes")
    _assert_true("..." in js, "a truncated digest carries an ellipsis")
    _assert_true(
        "SHORTBUT; " in js,
        "a short folded message appears verbatim, without an ellipsis",
    )
    _assert_true(
        "[compacted 3 messages]" in js, "the digest counts what folded"
    )
    _assert_true("tail-msg" in js, "the newest message is kept verbatim")
    _assert_true("SYS" in js, "the first message is kept verbatim")
    _assert_true(
        ("E" * 80 + "; ") in js,
        "an exactly-80-byte message ends cleanly, without an ellipsis",
    )


def main() raises:
    test_session_build()
    test_compact_folds()
    test_session_persistence()
    test_compact_edges_budget_zero_short_and_title()
    print("ALL PASS")
