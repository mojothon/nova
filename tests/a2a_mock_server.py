#!/usr/bin/env python3
"""Tiny A2A mock server used by tests/test_a2a_client.mojo and
tests/test_agent_peers.mojo (test-only).

Simulates a remote A2A agent reachable over HTTP.  Implements the
Nova A2A wire surface that `nova.a2a.client.A2AClient` speaks:

- GET  /a2a/card          -> AgentCard JSON (name/url/skills/capabilities)
- POST /a2a/tasks         -> body {"message": ...}; creates a task and
                             "executes" it synchronously (submitted ->
                             working -> completed) with a text artifact
                             "Result for: <message>"
- GET  /a2a/tasks/{id}    -> full task JSON (status/history/artifacts)
- POST /a2a/tasks/{id}/message -> appends a message, echoes the task

A task's artifact follows the A2A shape::

    artifacts: [{"name": "result", "parts": [{"text": "Result for: ..."}]}]

Usage: python3 a2a_mock_server.py [port]   (prints the bound port to stdout)
"""

import json
import sys
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from mock_watchdog import start_parent_watchdog

TASKS = {}
PUSH_URLS = {}


def _now():
    import datetime

    return datetime.datetime.now().isoformat()


_CARD = {
    "name": "mock-researcher",
    "url": "http://127.0.0.1/a2a",
    "description": "A mock remote agent for tests",
    "version": "1.0.0",
    "protocolVersion": "0.3.0",
    "skills": [
        {"id": "summarize", "name": "Summarize",
         "description": "Summarize a document"}
    ],
    "capabilities": {"streaming": True},
}


def _new_task(message):
    task_id = "task-" + uuid.uuid4().hex[:12]
    return {
        "id": task_id,
        "status": "completed",
        "contextId": "",
        "createdAt": _now(),
        "history": [
            {"status": "submitted", "timestamp": _now()},
            {"status": "working", "timestamp": _now()},
            {"status": "completed", "timestamp": _now()},
        ],
        "messages": [
            {"role": "user", "content": message},
            {"role": "agent", "content": "Result for: " + message},
        ],
        "artifacts": [
            {
                "name": "result",
                "parts": [{"text": "Result for: " + message}],
            }
        ],
    }


class _Handler(BaseHTTPRequestHandler):
    def _send_json(self, obj, status=200):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _read_body(self):
        length = int(self.headers.get("Content-Length", 0) or 0)
        raw = self.rfile.read(length).decode("utf-8")
        try:
            return json.loads(raw) if raw else {}
        except Exception:
            return {}

    def do_GET(self):
        if self.path == "/a2a/card":
            self._send_json(_CARD)
            return
        if self.path == "/.well-known/agent-card.json":
            # Standard discovery endpoint at the origin root.
            self._send_json(_CARD)
            return
        if self.path.startswith("/a2a/tasks/"):
            rest = self.path[len("/a2a/tasks/"):]
            if rest.endswith("/stream"):
                # SSE event stream: replay the task lifecycle then close.
                task_id = rest[: -len("/stream")]
                task = TASKS.get(task_id)
                if task is None:
                    self._send_json({"error": "task not found: " + task_id}, 404)
                    return
                events = [{"type": "task:created", "taskId": task_id}]
                for h in task.get("history", []):
                    events.append(
                        {"type": "task:status", "taskId": task_id, "status": h["status"]}
                    )
                for art in task.get("artifacts", []):
                    events.append(
                        {"type": "task:artifact", "taskId": task_id, "artifact": art}
                    )
                events.append({"type": "task:completed", "taskId": task_id})
                body = "".join("data: " + json.dumps(e) + "\n\n" for e in events)
                data = body.encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                return
            task_id = rest
            task = TASKS.get(task_id)
            if task is None:
                self._send_json({"error": "task not found: " + task_id}, 404)
                return
            self._send_json(task)
            return
        self._send_json({"error": "unknown path " + self.path}, 404)

    def do_POST(self):
        body = self._read_body()
        if self.path == "/a2a/tasks":
            message = str(body.get("message", ""))
            task = _new_task(message)
            TASKS[task["id"]] = task
            self._send_json(
                {"task_id": task["id"], "status": task["status"]}, 200
            )
            return
        if self.path.startswith("/a2a/tasks/"):
            rest = self.path[len("/a2a/tasks/"):]
            if rest.endswith("/pushNotificationConfig"):
                task_id = rest[: -len("/pushNotificationConfig")]
                if task_id not in TASKS:
                    self._send_json({"error": "task not found"}, 404)
                    return
                url = str(body.get("url", ""))
                if not url:
                    self._send_json({"error": "missing url"}, 400)
                    return
                PUSH_URLS[task_id] = url
                self._send_json({"registered": True}, 200)
                return
            # /a2a/tasks/{id}/message

            if rest.endswith("/message"):
                task_id = rest[: -len("/message")]
                task = TASKS.get(task_id)
                if task is None:
                    self._send_json({"error": "task not found: " + task_id}, 404)
                    return
                msg = str(body.get("message", ""))
                task["messages"].append(
                    {"role": "user", "content": msg}
                )
                self._send_json(task, 200)
                return
            self._send_json({"error": "unknown path " + self.path}, 404)
            return
        self._send_json({"error": "unknown path " + self.path}, 404)

    def log_message(self, fmt, *args):  # type: ignore # silence request logging
        pass


def main():
    start_parent_watchdog()
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    server = ThreadingHTTPServer(("127.0.0.1", port), _Handler)
    print(server.server_address[1], flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
