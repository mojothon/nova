"""A2A Client — call remote A2A agents from Nova (inter-agent collaboration).

Implements the client side of Nova's A2A wire surface (see
``tests/a2a_mock_server.py`` for the exact contract), using Flare's
native ``HttpClient`` (no Python ``urllib`` dependency, mirroring
``McpClient``):

- ``fetch_card()`` — GET the remote agent's AgentCard (name/skills)
- ``create_task(message)`` — POST a new task; returns the task id
- ``send_message(task_id, message)`` — append a message to a task
- ``get_task(task_id)`` — full task JSON (status/history/artifacts)
- ``get_task_status(task_id)`` — the task's status string
- ``extract_artifact_text(task_json)`` — join text parts of artifacts

The task lifecycle mirrors the A2A protocol (submitted / working /
completed / failed / ...) so a Nova-hosted ``Agent`` can route subtasks
to peer agents and wait for their results.

Quick start::

    from nova.a2a import A2AClient

    var peer = A2AClient("http://127.0.0.1:8123/a2a")
    var task_id = peer.create_task("Summarize the docs")
    var status = peer.get_task_status(task_id)   # "completed"
    var result = peer.extract_artifact_text(peer.get_task(task_id))

Every remote call raises ``Error`` on HTTP failure or bad payloads.
"""

from std.collections import List
from std.memory import unsafe_memcpy
from std.python import Python, PythonObject
from json.value import Value
from json.prelude import loads, dumps

from nova.http.client import ClientConfig, HttpClient, RetryPolicy, Timeout, request
from nova.http.request import Request, Method


# ══════════════════════════════════════════════════════════════════════════════
# Byte helpers
# ══════════════════════════════════════════════════════════════════════════════


def _str_to_bytes(s: String) raises -> List[UInt8]:
    """Convert a String to raw UTF-8 bytes."""
    var n = s.byte_length()
    var out = List[UInt8]()
    if n == 0:
        return out^
    out.resize(n, UInt8(0))
    var src = s.as_bytes()
    unsafe_memcpy(dest=out.unsafe_ptr(), src=src.unsafe_ptr(), count=n)
    return out^


def _object_has(obj: Value, key: String) raises -> Bool:
    """Return True if *obj* (a JSON object) contains *key*."""
    if not obj.is_object():
        return False
    var keys = obj.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def _join_url(base: String, path: String) -> String:
    """Join a base URL (possibly trailing slash) with a path segment."""
    var b = base
    if b.endswith("/"):
        var n = b.byte_length()
        b = String(b[byte = 0 : n - 1]).copy()
    return b + "/" + path


def _origin_url(url: String) -> String:
    """Strip any path from *url*, keeping ``scheme://host[:port]``.

    Used for protocol-fixed discovery paths (``/.well-known/...``),
    which live at the origin root, not under a mount path.
    """
    var scheme_end = url.find("://")
    if scheme_end < 0:
        return url
    var rest = String(url[byte = scheme_end + 3 :])
    var slash = rest.find("/")
    if slash < 0:
        return url
    return String(url[byte = 0 : scheme_end + 3 + slash])


def _split_lines(s: String) raises -> List[String]:
    """Split *s* on '\\n' (SSE frame boundaries)."""
    var spans = s.split("\n")
    var out = List[String]()
    for i in range(len(spans)):
        out.append(String(spans[i]))
    return out^


def _trim_ws(s: String) raises -> String:
    """Strip leading/trailing ASCII whitespace from *s*."""
    return String(PythonObject(s).strip(PythonObject(" \r\t")))


# ══════════════════════════════════════════════════════════════════════════════
# A2AClient
# ══════════════════════════════════════════════════════════════════════════════


struct A2AClient(Movable, Copyable):
    """A client connection to one remote A2A agent.

    Thread/connection model: each call opens a fresh one-shot
    ``HttpClient`` (connection: close), same as ``McpClient`` — agent
    subtask routing is low-rate, so the per-call dial cost is
    negligible.
    """

    var base_url: String
    var timeout_ms: Int
    var max_retries: Int
    """Extra attempts for idempotent calls (``fetch_card``, ``discover``).

    POSTs (``tasks``, ``tasks/{id}/message``) are never retried:
    sending a task twice creates it twice.  The gate lives in :class:`RetryPolicy`, not
    here — this is only the count.
    """

    def __init__(
        out self,
        base_url: String,
        timeout_ms: Int = 8_000,
        max_retries: Int = 0,
    ):
        self.base_url = base_url
        self.timeout_ms = timeout_ms
        self.max_retries = max_retries

    def policy(self) -> RetryPolicy:
        """The retry policy every remote call runs under."""
        if self.max_retries <= 0:
            return RetryPolicy()
        return RetryPolicy(max_retries=self.max_retries, backoff_factor=0.25)

    # ── remote calls ─────────────────────────────────────────────────────

    def fetch_card(mut self) raises -> String:
        """Return the remote agent's AgentCard as a JSON string."""
        return self._get(_join_url(self.base_url, "card"))

    def discover(mut self) raises -> String:
        """Fetch the standard AgentCard discovery document.

        GETs ``/.well-known/agent-card.json`` at the origin root (the
        protocol-fixed discovery path, independent of the mount path).
        Raise ``Error`` if the agent does not publish one.
        """
        return self._get(
            _join_url(_origin_url(self.base_url), ".well-known/agent-card.json")
        )

    def create_task(mut self, message: String) raises -> String:
        """Create a task on the remote agent; return its task id."""
        var body = loads("{}")
        body.set("message", Value(message))
        var text = self._post(_join_url(self.base_url, "tasks"), dumps(body))
        var val = loads(text)
        return val["task_id"].string_value()

    def send_message(mut self, task_id: String, message: String) raises -> String:
        """Append a message to a task; return the updated task JSON."""
        var body = loads("{}")
        body.set("message", Value(message))
        return self._post(
            _join_url(self.base_url, "tasks/" + task_id + "/message"),
            dumps(body),
        )

    def set_push_notification(
        mut self, task_id: String, url: String
    ) raises -> String:
        """Register a pushNotifications webhook for *task_id*.

        The server POSTs a ``status-update`` document to *url* when the
        task reaches a terminal state, so the caller can drop the
        get_task/poll loop for long-running work.
        """
        var body = loads("{}")
        body.set("url", Value(url))
        return self._post(
            _join_url(self.base_url, "tasks/" + task_id + "/pushNotificationConfig"),
            dumps(body),
        )

    def get_task(mut self, task_id: String) raises -> String:
        """Return a task's full JSON (status/history/artifacts)."""
        return self._get(_join_url(self.base_url, "tasks/" + task_id))

    def get_task_status(mut self, task_id: String) raises -> String:
        """Return a task's status string ("" if absent)."""
        var val = loads(self.get_task(task_id))
        if val.is_object() and _object_has(val, "status"):
            return val["status"].string_value()
        return ""

    def extract_artifact_text(mut self, task_json: String) raises -> String:
        """Concatenate the text parts of a task's artifacts.

        A2A artifacts are ``[{"name": ..., "parts": [{"text": ...}]}]``;
        text parts across artifacts are joined in order.
        """
        var val = loads(task_json)
        if not (val.is_object() and _object_has(val, "artifacts")):
            return ""
        var arts = val["artifacts"].array_items()
        var out = ""
        for i in range(len(arts)):
            var art = arts[i].copy()
            if not (art.is_object() and _object_has(art, "parts")):
                continue
            var parts = art["parts"].array_items()
            for j in range(len(parts)):
                var part = parts[j].copy()
                if part.is_object() and _object_has(part, "text"):
                    out += part["text"].string_value()
        return out

    def stream_task(mut self, task_id: String) raises -> List[String]:
        """Fetch a task's SSE event stream; return event payloads in order.

        GET ``tasks/{id}/stream``.  The server emits ``data: {...}``
        SSE lines and closes the connection once the task reaches a
        terminal state, so a single request yields the whole event
        sequence — this replaces poll-the-status looping with one
        streaming read.  ``data: [DONE]`` and blank lines are skipped.
        """
        var text = self._get(
            _join_url(self.base_url, "tasks/" + task_id + "/stream")
        )
        var events = List[String]()
        var lines = _split_lines(text)
        for i in range(len(lines)):
            var line = lines[i]
            if not line.startswith("data:"):
                continue
            var payload = _trim_ws(String(line[byte=5:]))
            if payload == "" or payload == "[DONE]":
                continue
            events.append(payload)
        return events^

    # ── transport ─────────────────────────────────────────────────────────

    def _get(mut self, url: String) raises -> String:
        var cfg = ClientConfig()
        cfg.set_timeout(Timeout.of(self.timeout_ms))
        cfg.set_retry(self.policy())
        var resp = request(cfg, Method.GET, url)
        if not resp.ok():
            raise Error("A2A HTTP " + String(resp.status) + ": " + resp.text())
        return resp.text()

    def _post(mut self, url: String, body: String) raises -> String:
        var cfg = ClientConfig()
        cfg.set_timeout(Timeout.of(self.timeout_ms))
        cfg.set_retry(self.policy())
        cfg.set_header("Content-Type", "application/json")
        var resp = request(cfg, Method.POST, url, body)
        if not resp.ok():
            raise Error("A2A HTTP " + String(resp.status) + ": " + resp.text())
        return resp.text()
