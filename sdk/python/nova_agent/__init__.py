"""nova_agent — Python client SDK for the Nova agent HTTP surface.

Mirrors ``nova.agent.http.register_agent``'s endpoints:

- ``POST /agent``            → :meth:`NovaAgentClient.run`
- ``POST /agent/stream``     → :meth:`NovaAgentClient.run_stream` / ``run_text``
- ``POST /agent/{id}/approve`` / ``reject`` → :meth:`.approve` / :meth:`.reject`
- ``GET  /agent/{id}``       → :meth:`.status`
- ``GET  /agent/tasks``      → :meth:`.tasks`

Zero dependencies (stdlib ``urllib``); the SSE reader is a plain
line iterator.  Errors surface as :class:`AgentError` (server-side
failure), :class:`ApprovalRequired` (the engine paused on a tool call
that needs human approval) or :class:`AgentUnavailable` (503).
"""

from __future__ import annotations

import json
import typing as _t
import urllib.error
import urllib.request

__all__ = [
    "AgentError",
    "AgentUnavailable",
    "ApprovalRequired",
    "NovaAgentClient",
]

__version__ = "0.1.0"


class AgentError(RuntimeError):
    """The agent run failed server-side (HTTP 502)."""

    def __init__(self, message: str, status: int, payload: dict):
        super().__init__(message)
        self.status = status
        self.payload = payload


class AgentUnavailable(RuntimeError):
    """The agent endpoint is not configured (HTTP 503)."""


class ApprovalRequired(Exception):
    """The engine paused awaiting human approval (HTTP 202).

    Resume the run with ``client.approval_id.approve()`` /
    ``.reject()``, or inspect :attr:`tool` / :attr:`payload`.
    """

    def __init__(self, payload: dict):
        super().__init__(
            f"awaiting approval: {payload.get('tool', '?')} "
            f"(approval_id={payload.get('approval_id', '?')})"
        )
        self.payload = payload
        self.approval_id: str = payload.get("approval_id", "")
        self.tool: str = payload.get("tool", "")


class NovaAgentClient:
    """HTTP client for a running Nova agent service.

    Args:
        base_url: Service root, e.g. ``"http://127.0.0.1:8000"``.
        timeout: Per-request timeout in seconds.
    """

    def __init__(self, base_url: str, timeout: float = 600.0):
        self.base_url = base_url.rstrip("/")
        self.timeout = timeout

    # ── low-level ────────────────────────────────────────────────────

    def _request(self, method: str, path: str, body: dict | None = None) -> tuple[int, dict]:
        url = f"{self.base_url}{path}"
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(
            url, data=data, method=method,
            headers={"Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                raw = resp.read()
                return resp.status, json.loads(raw) if raw else {}
        except urllib.error.HTTPError as exc:
            raw = exc.read()
            try:
                payload = json.loads(raw) if raw else {}
            except ValueError:
                payload = {"error": raw.decode(errors="replace")}
            return exc.code, payload

    def _check(self, status: int, payload: dict) -> dict:
        if status == 202:
            raise ApprovalRequired(payload)
        if status == 503:
            raise AgentUnavailable(payload.get("error", "agent not configured"))
        if status >= 400:
            raise AgentError(payload.get("error", f"HTTP {status}"), status, payload)
        return payload

    # ── agent surface ────────────────────────────────────────────────

    def run(self, message: str) -> dict:
        """Run the agent to completion.  Returns the result payload
        (``{content, turns, tool_calls, trace, task_id}``).

        Raises:
            ValueError: empty *message* (mirrors nova's 400).
            ApprovalRequired: HTTP 202 — the engine paused.
            AgentUnavailable: HTTP 503 — agent not configured.
            AgentError: HTTP 4xx/5xx otherwise.
        """
        if not message:
            raise ValueError("message must be non-empty")
        status, payload = self._request("POST", "/agent", {"message": message})
        return self._check(status, payload)

    def run_stream(self, message: str) -> _t.Iterator[dict]:
        """Run the agent via ``POST /agent/stream``, yielding each SSE
        ``data: {...}`` frame as a parsed dict (deltas, tool-call events
        and the final frame interleaved, in wire order).
        """
        if not message:
            raise ValueError("message must be non-empty")
        url = f"{self.base_url}/agent/stream"
        req = urllib.request.Request(
            url, data=json.dumps({"message": message}).encode(),
            method="POST", headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=self.timeout) as resp:
            for line in resp:
                line = line.decode("utf-8").strip()
                if not line.startswith("data: "):
                    continue
                yield json.loads(line[len("data: "):])

    def run_text(self, message: str) -> str:
        """Convenience over :meth:`run_stream`: return the assistant
        text.  The server's authoritative final ``content`` frame wins;
        delta frames are the fallback when the service doesn't send one.
        """
        parts: list[str] = []
        final: str | None = None
        for frame in self.run_stream(message):
            if isinstance(frame.get("content"), str) and frame.get("type") == "final":
                final = frame["content"]
            elif "delta" in frame:
                parts.append(frame["delta"])
        return final if final is not None else "".join(parts)

    def approve(self, approval_id: str) -> dict:
        """Approve the paused tool call and resume the run."""
        status, payload = self._request("POST", f"/agent/{approval_id}/approve")
        return self._check(status, payload)

    def reject(self, approval_id: str) -> dict:
        """Reject the paused tool call."""
        status, payload = self._request("POST", f"/agent/{approval_id}/reject")
        return self._check(status, payload)

    def status(self, approval_id: str) -> dict:
        """Poll an approval's state."""
        status, payload = self._request("GET", f"/agent/{approval_id}")
        return self._check(status, payload)

    def tasks(self) -> list[dict]:
        """List persisted agent tasks."""
        status, payload = self._request("GET", "/agent/tasks")
        self._check(status, payload)
        return payload.get("tasks", [])
