"""nova_sdk — legacy in-tree Python client for the nova Agent HTTP API.

New projects should use the packaged ``nova-agent`` SDK under ``sdk/python``
(``from nova_agent import NovaAgentClient``).  This mirror is kept only for
existing source-tree imports.

Wraps the HTTP surface mounted by ``nova.agent.http.register_agent_http``
(``POST /agent``, ``POST /agent/stream``, approval endpoints, task and event
listing).  Uses only the Python standard library, so it works against any
deployment of a compiled nova server over plain JSON/SSE.

Typical use::

    from nova_sdk import NovaAgent

    agent = NovaAgent("http://127.0.0.1:8080")
    out = agent.run("write a haiku about mojo")
    print(out["content"])
"""

from __future__ import annotations

import json
import urllib.error
import urllib.request
from typing import Any, Dict, Generator, List, Optional


class NovaAgentError(RuntimeError):
    """Raised when the nova agent endpoint returns a non-2xx status."""

    def __init__(self, status: int, body: str):
        self.status = status
        self.body = body
        super().__init__(f"nova agent HTTP {status}: {body[:300]}")


class NovaAgent:
    """Minimal client for nova's agent HTTP surface.

    Args:
        base_url: Server origin, e.g. ``http://127.0.0.1:8080``.
        path: Path prefix under which the agent endpoints are mounted
            (default ``/agent``).
        api_key: Optional ``Authorization: Bearer`` value sent on every
            request (matches ``mcp_set_oauth_required``-style gateways).
        timeout: Default per-request timeout in seconds.
    """

    def __init__(
        self,
        base_url: str,
        path: str = "/agent",
        api_key: Optional[str] = None,
        timeout: float = 60.0,
    ):
        self.base_url = base_url.rstrip("/")
        self.path = path.rstrip("/") or "/agent"
        self.api_key = api_key
        self.timeout = timeout

    # ── core ────────────────────────────────────────────────────────────────

    def run(self, message: str, timeout: Optional[float] = None) -> Dict[str, Any]:
        """Run one agent turn; return the parsed ``{content, ...}`` dict.

        Raises :class:`NovaAgentError` on non-2xx (``502`` when the run
        failed, ``503`` when the agent is not configured).
        """
        return self.run_raw(message, timeout=timeout).json()

    def run_raw(self, message: str, timeout: Optional[float] = None):
        """Run one agent turn; return the raw HTTP response object."""
        if not message:
            raise ValueError("message must be non-empty")
        body = json.dumps({"message": message}).encode("utf-8")
        return self._post("", body, timeout=timeout)

    def run_stream(
        self, message: str, timeout: Optional[float] = None
    ) -> Generator[str, None, None]:
        """POST ``/agent/stream``; yield each ``data:`` payload as text.

        The server streams SSE ``data:`` frames (final answer + turn
        updates).  Only frames carrying data are yielded; the trailing
        ``[DONE]`` marker is dropped.
        """
        if not message:
            raise ValueError("message must be non-empty")
        body = json.dumps({"message": message}).encode("utf-8")
        resp = self._post("/stream", body, timeout=timeout, stream=True)
        yield from self._iter_sse_data(resp)

    # ── approvals (human-in-the-loop) ───────────────────────────────────────

    def approve(self, approval_id: str) -> Dict[str, Any]:
        """Approve a pending tool call; return the resume response."""
        return self._post_json(f"/{approval_id}/approve", {})

    def reject(self, approval_id: str) -> Dict[str, Any]:
        """Reject a pending tool call; return the resume response."""
        return self._post_json(f"/{approval_id}/reject", {})

    def approval_status(self, approval_id: str) -> Dict[str, Any]:
        """Fetch one approval's current status."""
        return self._get_json(f"/{approval_id}")

    # ── tasks / events ──────────────────────────────────────────────────────

    def list_tasks(self, limit: int = 20) -> List[Dict[str, Any]]:
        """List recent agent tasks, newest first."""
        return self._get_json(f"/tasks?limit={int(limit)}")

    def get_task(self, task_id: str) -> Dict[str, Any]:
        """Fetch one task by id."""
        return self._get_json(f"/tasks/{task_id}")

    def stream_events(
        self, timeout: Optional[float] = None
    ) -> Generator[str, None, None]:
        """Subscribe to the agent SSE event feed (replay + live)."""
        resp = self._get("/events", timeout=timeout, stream=True)
        yield from self._iter_sse_data(resp)

    # ── plumbing ────────────────────────────────────────────────────────────

    def _post_json(self, suffix: str, payload: dict) -> Dict[str, Any]:
        body = json.dumps(payload).encode("utf-8")
        return self._post(suffix, body).json()

    def _get_json(self, suffix: str) -> Dict[str, Any]:
        return self._get(suffix).json()

    def _post(self, suffix: str, body: bytes, timeout=None, stream=False):
        url = self._url(suffix)
        req = urllib.request.Request(url, data=body, method="POST")
        req.add_header("Content-Type", "application/json")
        if self.api_key:
            req.add_header("Authorization", f"Bearer {self.api_key}")
        return self._open(req, timeout=timeout, stream=stream)

    def _get(self, suffix: str, timeout=None, stream=False):
        req = urllib.request.Request(self._url(suffix), method="GET")
        if self.api_key:
            req.add_header("Authorization", f"Bearer {self.api_key}")
        return self._open(req, timeout=timeout, stream=stream)

    def _open(self, req, timeout=None, stream=False):
        timeout = timeout if timeout is not None else self.timeout
        try:
            resp = urllib.request.urlopen(req, timeout=timeout)
        except urllib.error.HTTPError as exc:
            raise NovaAgentError(exc.code, exc.read().decode("utf-8", "replace"))
        if stream:
            return _StreamingResponse(resp)
        return _Response(resp)

    def _url(self, suffix: str) -> str:
        if not suffix:
            return f"{self.base_url}{self.path}"
        return f"{self.base_url}{self.path}/{suffix.lstrip('/')}"

    @staticmethod
    def _iter_sse_data(resp) -> Generator[str, None, None]:
        """Extract ``data:`` lines from an SSE body, skipping blanks/DONE."""
        with resp:
            for raw in resp.iter_lines():
                line = raw.strip()
                if not line.startswith("data:"):
                    continue
                payload = line[len("data:"):].strip()
                if not payload or payload == "[DONE]":
                    continue
                yield payload


class _Response:
    """Buffered HTTP response with a small requests-like surface."""

    def __init__(self, resp):
        self.status = resp.status
        self._body = resp.read()

    def text(self) -> str:
        return self._body.decode("utf-8", "replace")

    def json(self) -> Dict[str, Any]:
        return json.loads(self.text())


class _StreamingResponse:
    """Line-iterable HTTP response for SSE consumption."""

    def __init__(self, resp):
        self._resp = resp
        self.status = resp.status

    def iter_lines(self) -> Generator[str, None, None]:
        for raw in self._resp:
            yield raw.decode("utf-8", "replace")

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self._resp.close()
        return False
