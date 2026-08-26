"""Multi-turn agent sessions: history + token-budget compaction (P2 ⑪).

A session is an OpenAI-style message list (``[{role, content}, ...]``)
plus a token budget.  When the estimated history exceeds the budget the
middle messages are folded into a single ``system`` summary line and the
newest ``keep_recent`` messages are preserved — the same idea as FireClaw's
``/compact`` but implemented locally with :func:`nova.llm.extra.estimate_tokens`
(no extra LLM round-trip).

Persistence rides on :mod:`nova.agent.store` — ``AgentPersistence`` owns the
``agent_sessions`` table and this module holds the in-memory representation:

::

    var p = AgentPersistence("/tmp/nova-agent.db")
    var s = AgentSession(session_id="s-1", token_budget=4096)
    s.add_user("build me a todo app")
    s.add_assistant("sure — here is the plan...")
    persist_save_session(p.conn, s.session_id, s.title,
                         s.messages_json(), s.token_budget, _now)
"""

from std.python import Python, PythonObject
from std.collections import List

from nova.llm.extra import estimate_tokens


struct AgentSession(Movable):
    """In-memory multi-turn history for an agent conversation.

    Args:
        session_id: Stable identifier persisted across processes.
        title: Human-readable session name (defaults to the id).
        token_budget: Estimated-token ceiling; :meth:`compact` folds history
            once the estimate exceeds it.
        keep_recent: Number of newest messages kept verbatim during
            compaction.
    """

    var session_id: String
    var title: String
    var token_budget: Int
    var keep_recent: Int
    var messages: PythonObject

    def __init__(
        out self,
        session_id: String,
        title: String = "",
        token_budget: Int = 4096,
        keep_recent: Int = 6,
    ) raises:
        self.session_id = session_id
        self.title = title if title != "" else session_id
        self.token_budget = token_budget
        self.keep_recent = keep_recent
        self.messages = Python.list()

    def __copyinit__(out self, other: Self):
        # Python list shallow-copy semantics: independent top-level list,
        # shared message dicts (read-only in practice after construction).
        self.session_id = other.session_id
        self.title = other.title
        self.token_budget = other.token_budget
        self.keep_recent = other.keep_recent
        self.messages = Python.evaluate("lambda l: list(l)")(other.messages)

    def __moveinit__(out self, owned existing: Self):
        self.session_id = existing.session_id
        self.title = existing.title
        self.token_budget = existing.token_budget
        self.keep_recent = existing.keep_recent
        self.messages = existing.messages

    def add_user(mut self, text: String) raises:
        self._append("user", text)

    def add_assistant(mut self, text: String) raises:
        self._append("assistant", text)

    def add_system(mut self, text: String) raises:
        self._append("system", text)

    def _append(mut self, role: String, text: String) raises:
        var msg = Python.dict()
        _ = msg.__setitem__(PythonObject("role"), value=PythonObject(role))
        _ = msg.__setitem__(PythonObject("content"), value=PythonObject(text))
        _ = self.messages.append(msg)

    def size(self) raises -> Int:
        """Number of messages in the history."""
        return Int(py=len(self.messages))

    def messages_json(self) raises -> String:
        """Serialize the history as a JSON array (for persistence)."""
        var py_json = Python.import_module("json")
        return String(py_json.dumps(self.messages))

    @staticmethod
    def from_json(session_id: String, messages_json: String) raises -> AgentSession:
        """Rebuild a session from a persisted JSON array."""
        var s = AgentSession(session_id=session_id)
        var py_json = Python.import_module("json")
        s.messages = py_json.loads(PythonObject(messages_json))
        return s^

    def estimate_tokens(self) raises -> Int:
        """Sum :func:`estimate_tokens` over every message content."""
        var total = 0
        for i in range(self.size()):
            var m = self.messages[i]
            var content = String(
                Python.evaluate("lambda d: d.get('content', '')")(m)
            )
            total += estimate_tokens(content)
        return total

    def over_budget(self) raises -> Bool:
        """True when the estimated history exceeds the token budget."""
        if self.token_budget <= 0:
            return False
        return self.estimate_tokens() > self.token_budget

    def compact(mut self) raises -> Bool:
        """Fold middle messages when over budget; returns True if folded.

        Strategy (FireClaw ``/compact``-inspired, local & deterministic):
        keep the first message (system prompt) and the newest
        ``keep_recent`` messages verbatim; every message in between is
        replaced by one ``system`` message that summarizes the dropped
        turns in a single line.  The fold is repeatable — a second call on
        the compacted history only folds again if the kept tail is itself
        over budget.
        """
        if not self.over_budget():
            return False
        var n = self.size()
        if n <= self.keep_recent + 1:
            return False
        var fold_end = n - self.keep_recent
        var folded = self.messages[1:fold_end]
        var summary = self._summarize_folded(folded)
        var kept = Python.list()
        # system prompt
        kept.append(self.messages[0])
        # folded summary
        var sum_msg = Python.dict()
        _ = sum_msg.__setitem__(
            PythonObject("role"), value=PythonObject("system")
        )
        _ = sum_msg.__setitem__(
            PythonObject("content"), value=PythonObject(summary)
        )
        kept.append(sum_msg)
        # recent tail
        for i in range(fold_end, n):
            kept.append(self.messages[i])
        self.messages = kept
        return True

    def _summarize_folded(self, folded: PythonObject) raises -> String:
        """One-line digest of dropped messages: role + first 80 chars."""
        var parts = List[String]()
        for i in range(Int(py=len(folded))):
            var m = folded[i]
            var role = String(
                Python.evaluate("lambda d: d.get('role', '')")(m)
            )
            var content = String(
                Python.evaluate("lambda d: d.get('content', '')")(m)
            )
            var snippet = content
            if snippet.byte_length() > 80:
                snippet = String(snippet[byte=0:80]) + "..."
            parts.append(String("[" + role + "] " + snippet))
        var sep = "; "
        var out = String("")
        for p in parts:
            out += p
            out += sep
        return "[compacted " + String(len(parts)) + " messages] " + out
