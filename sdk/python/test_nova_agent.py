"""Unit tests for the nova_agent Python SDK (no dependencies).

The tests spin up a stdlib ``http.server`` stub that mimics the nova
agent HTTP surface (``POST /agent``, ``POST /agent/stream``, approve/
reject/status/tasks) and drive the client against it.  Run:

    python3 sdk/python/test_nova_agent.py
"""

import io
import json
import os
import sys
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, __file__.rsplit("/", 1)[0])

from nova_agent import (  # noqa: E402
    AgentError,
    ApprovalRequired,
    NovaAgentClient,
)


class _Stub(BaseHTTPRequestHandler):
    """Route table mirroring nova's register_agent() endpoints."""

    def log_message(self, *args):  # silence
        pass

    def _json(self, code, payload):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        req = json.loads(self.rfile.read(n) or b"{}")
        if self.path == "/agent":
            msg = req.get("message", "")
            if msg == "":
                self._json(400, {"error": "missing \"message\" field"})
            elif msg == "pause":
                self._json(202, {
                    "status": "awaiting_approval", "approval_id": "ap-1",
                    "tool": "bash", "task_id": "t-1"})
            elif msg == "boom":
                self._json(502, {"error": "LLM unreachable"})
            else:
                self._json(200, {"content": f"echo:{msg}", "turns": 1,
                                 "tool_calls": 0, "trace": "", "task_id": "t-9"})
        elif self.path == "/agent/stream":
            frames = ["hello", " world"]
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for f in frames:
                payload = json.dumps({"delta": f}).encode()
                self.wfile.write(b"data: " + payload + b"\n\n")
            self.wfile.write(b"data: {\"type\":\"final\",\"content\":\"hello world\"}\n\n")
        elif self.path == "/agent/ap-1/approve":
            self._json(200, {"status": "resumed", "task_id": "t-1"})
        elif self.path == "/agent/ap-1/reject":
            self._json(200, {"status": "rejected", "task_id": "t-1"})
        else:
            self._json(404, {"error": "no route"})

    def do_GET(self):
        if self.path == "/agent/ap-1":
            self._json(200, {"status": "awaiting_approval", "approval_id": "ap-1"})
        elif self.path == "/agent/tasks":
            self._json(200, {"tasks": [{"task_id": "t-1", "status": "completed"}]})
        else:
            self._json(404, {"error": "no route"})


class NovaAgentClientTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # urllib honours HTTP_PROXY; Python's bypass check does not understand
        # CIDR entries like `127.0.0.0/8`, only exact hosts.  CI/dev machines
        # with a proxy would otherwise send these loopback requests to it.
        cls._no_proxy = {key: os.environ.get(key)
                         for key in ("no_proxy", "NO_PROXY")}
        for key, old in cls._no_proxy.items():
            entries = [part for part in (old or "").split(",") if part]
            if "127.0.0.1" not in entries:
                entries.append("127.0.0.1")
            os.environ[key] = ",".join(entries)

        cls.httpd = ThreadingHTTPServer(("127.0.0.1", 0), _Stub)
        cls.port = cls.httpd.server_address[1]
        cls.thread = threading.Thread(target=cls.httpd.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        for key, old in cls._no_proxy.items():
            if old is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = old

    def _client(self):
        return NovaAgentClient(f"http://127.0.0.1:{self.port}")

    def test_run_ok(self):
        out = self._client().run("hi")
        self.assertEqual(out["content"], "echo:hi")
        self.assertEqual(out["turns"], 1)

    def test_run_empty_message_raises_validation(self):
        with self.assertRaises(ValueError):
            self._client().run("")

    def test_run_approval(self):
        with self.assertRaises(ApprovalRequired) as ctx:
            self._client().run("pause")
        self.assertEqual(ctx.exception.approval_id, "ap-1")
        self.assertEqual(ctx.exception.tool, "bash")

    def test_run_server_error(self):
        with self.assertRaises(AgentError) as ctx:
            self._client().run("boom")
        self.assertIn("LLM unreachable", str(ctx.exception))

    def test_approve_reject_status(self):
        c = self._client()
        self.assertEqual(c.approve("ap-1")["status"], "resumed")
        self.assertEqual(c.reject("ap-1")["status"], "rejected")
        self.assertEqual(c.status("ap-1")["approval_id"], "ap-1")

    def test_tasks(self):
        self.assertEqual(self._client().tasks()[0]["task_id"], "t-1")

    def test_run_stream_frames(self):
        frames = list(self._client().run_stream("hi"))
        self.assertEqual(frames[0]["delta"], "hello")
        self.assertEqual(frames[1]["delta"], " world")
        self.assertEqual(frames[-1]["type"], "final")

    def test_stream_accumulates_content(self):
        c = self._client()
        text = c.run_text("hi")
        self.assertEqual(text, "hello world")


if __name__ == "__main__":
    unittest.main(verbosity=2)
