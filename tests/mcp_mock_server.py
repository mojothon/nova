#!/usr/bin/env python3
"""Tiny MCP mock server used by tests/test_mcp_client.mojo (test-only).

Implements just enough of the MCP Streamable HTTP transport
(2024-11-05) to exercise Nova's McpClient end to end:

- initialize -> serverInfo + capabilities (tools + resources)
- notifications/initialized -> 202
- tools/list -> two tools (greet, add)
- tools/call -> greeting / arithmetic results
- resources/list -> one resource
- resources/read -> a fixed body
- prompts/list -> one prompt (summarize, with one argument)
- prompts/get -> a user message echoing the argument
- ping -> {}
- test/sse -> SSE-framed response (exercises client SSE extraction)
- any other method -> JSON-RPC error -32601

Every JSON response carries a ``MCP-Session-Id: sess-123`` header so the
client's session-id capture/echo path is covered.

Usage: python3 mcp_mock_server.py [port] [--sleep SECONDS] [--flaky N]
       (prints the bound port to stdout; --sleep adds a per-tools/call
        delay so the agent's parallel tool executor is measurable;
        --flaky N answers the first N POSTs with 503 + Retry-After: 0,
        which is how the retry-policy tests make a call fail twice and
        still succeed)
"""

import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from mock_watchdog import start_parent_watchdog

_ERR = object()

_PROTO = "2024-11-05"
_SESSION = "sess-123"

# Optional per-tools/call delay plus a concurrency gauge: the parallel
# tool-call test asserts peak in-flight requests (``test/stats``) to prove
# calls overlap instead of queueing.
_SLEEP = 0.0
_ACTIVE = 0
_MAX_CONCURRENT = 0

# The last Authorization header seen on the SSE GET wire and on the JSON-RPC
# POST config, separately — the with_bearer tests must be able to prove the
# token rides BOTH transports, and a missing header must not erase the last
# recorded one.
_LAST_GET_AUTH = None
_LAST_POST_AUTH = None

# Per-connection request gauge: the largest number of POSTs served by any
# single keep-alive connection. The pooled-client test asserts this grows
# past 5 to prove McpClient(use_pool=True) reuses one connection instead of
# dialing per RPC.
_MAX_PER_CONN = 0

# Retry-policy gauges: how many POSTs were served in total, and how many
# 503s the server still owes.  ``test/stats`` reports the total, so a test
# can assert a call was *retried* rather than given up on.
_TOTAL_REQ = 0
_FLAKY = 0
# ``tools/list`` count: lets a test prove McpClient caches discovery
# instead of re-issuing an RPC per fan-out batch.
_TOOLS_LIST_REQ = 0
_LOCK = threading.Lock()


def _enter():
    global _ACTIVE, _MAX_CONCURRENT
    with _LOCK:
        _ACTIVE += 1
        if _ACTIVE > _MAX_CONCURRENT:
            _MAX_CONCURRENT = _ACTIVE


def _leave():
    global _ACTIVE
    with _LOCK:
        _ACTIVE -= 1


class _Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def setup(self):
        # One handler instance lives for the whole connection (keep-alive
        # loop), so this gauge is per-connection.
        self._conn_requests = 0
        super().setup()

    def do_GET(self):
        """Streamable-HTTP SSE subscription endpoint for client SSE tests.

        ``GET /mcp`` (with ``MCP-Session-Id``) returns a ``text/event-stream``
        body: a hello frame, then ``notify`` notification frames.  Query
        params:

        - ``mode=short`` (default): close the connection after the frames
          (close-delimited body — exercises client EOF handling)
        - ``mode=long``: keep the connection open, emitting ``: keep-alive``
          heartbeats until the client disconnects (exercises client receive
          timeouts)
        - ``notify=N``: number of notification frames (default 2)
        """
        global _LAST_GET_AUTH
        if self.headers.get("Authorization"):
            _LAST_GET_AUTH = self.headers.get("Authorization")
        path = self.path.split("?", 1)[0]
        if path != "/mcp":
            self.send_error(404)
            return
        if self.headers.get("MCP-Session-Id") != _SESSION:
            self._send_json(
                {"jsonrpc": "2.0", "id": None,
                 "error": {"code": -32000,
                           "message": "Missing MCP-Session-Id header"}},
                status=400,
            )
            return
        query = {}
        if "?" in self.path:
            for part in self.path.split("?", 1)[1].split("&"):
                if "=" in part:
                    k, v = part.split("=", 1)
                    query[k] = v
        mode = query.get("mode", "short")
        n = int(query.get("notify", "2") or 2)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("MCP-Session-Id", _SESSION)
        self.end_headers()
        try:
            self._write_sse("notifications/hello", {"text": "connected"})
            for i in range(n):
                self._write_sse(
                    "notifications/message",
                    {"level": "info", "data": "sse-notify-%d" % i},
                )
            self.wfile.flush()
            if mode == "long":
                while True:
                    time.sleep(0.2)
                    self.wfile.write(b": keep-alive\n\n")
                    self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _write_sse(self, method, params):
        payload = {"jsonrpc": "2.0", "method": method, "params": params}
        self.wfile.write(
            ("data: " + json.dumps(payload) + "\n\n").encode("utf-8")
        )

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0) or 0)
        raw = self.rfile.read(length).decode("utf-8")
        self._conn_requests += 1
        global _TOTAL_REQ, _FLAKY
        global _LAST_POST_AUTH
        if self.headers.get("Authorization"):
            _LAST_POST_AUTH = self.headers.get("Authorization")
        with _LOCK:
            _TOTAL_REQ += 1
            owe = _FLAKY
            if _FLAKY > 0:
                _FLAKY -= 1
        if owe > 0:
            # 503 with a zero Retry-After: retryable, and cheap to retry.
            self.send_response(503)
            self.send_header("Retry-After", "0")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        global _MAX_PER_CONN
        if self._conn_requests > _MAX_PER_CONN:
            _MAX_PER_CONN = self._conn_requests
        try:
            req = json.loads(raw)
        except Exception:
            self._send_json({"jsonrpc": "2.0", "id": None,
                             "error": {"code": -32700, "message": "Parse error"}})
            return

        method = req.get("method", "")
        if "id" not in req:
            # JSON-RPC notification — HTTP/1.1 keep-alive responses MUST
            # carry a Content-Length (or Transfer-Encoding); without it the
            # client cannot delimit the message and pooled/keep-alive
            # connections hang reading the body.
            self.send_response(202)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        rid = req.get("id")

        if method == "test/sse":
            payload = {"jsonrpc": "2.0", "id": rid, "result": {"sse": True}}
            body = ("data: " + json.dumps(payload) + "\n\n").encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("MCP-Session-Id", _SESSION)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        result = self._dispatch(method, req.get("params", {}) or {})
        if result is _ERR:
            self._send_json({"jsonrpc": "2.0", "id": rid,
                             "error": {"code": -32601, "message": "Method not found"}})
        else:
            self._send_json({"jsonrpc": "2.0", "id": rid, "result": result})

    def _dispatch(self, method, params):
        global _LAST_GET_AUTH, _LAST_POST_AUTH
        global _TOTAL_REQ
        global _MAX_PER_CONN
        global _TOOLS_LIST_REQ
        if method == "initialize":
            return {"protocolVersion": _PROTO,
                    "serverInfo": {"name": "MockServer", "version": "2.0"},
                    "capabilities": {"tools": {}, "resources": {},
                                     "prompts": {}}}
        if method == "tools/list":
            with _LOCK:
                _TOOLS_LIST_REQ += 1
            return {"tools": [
                {"name": "greet", "description": "Greet a user",
                 "inputSchema": {"type": "object",
                                 "properties": {"name": {"type": "string"}}}},
                {"name": "add", "description": "Add two integers",
                 "inputSchema": {"type": "object"},
                 # Declares an integer result so agent tests can prove
                 # output-schema validation (and its mismatch payload).
                 "outputSchema": {"type": "integer"}},
            ]}
        if method == "tools/call":
            _enter()
            try:
                if _SLEEP > 0:
                    time.sleep(_SLEEP)
                name = params.get("name", "")
                args = params.get("arguments", {}) or {}
                if name == "greet":
                    return {"content": [{"type": "text",
                                         "text": "Hello, " + str(args.get("name", "World")) + "!"}]}
                if name == "add":
                    a = args.get("a", 0) or 0
                    b = args.get("b", 0) or 0
                    if args.get("bad"):
                        # Deliberately violates add's declared integer
                        # outputSchema ("not-a-number" is not JSON) so agent
                        # tests can assert the schema-mismatch payload.
                        return {"content": [{"type": "text",
                                             "text": "not-a-number"}]}
                    return {"content": [{"type": "text", "text": str(a + b)}]}
                return {"content": [{"type": "text", "text": "unknown tool"}], "isError": True}
            finally:
                _leave()
        if method == "resources/list":
            return {"resources": [
                {"uri": "file:///readme", "name": "README",
                 "description": "The readme"}]}
        if method == "resources/read":
            return {"contents": [
                {"uri": params.get("uri", ""), "mimeType": "text/plain",
                 "text": "resource body"}]}
        if method == "prompts/list":
            return {"prompts": [
                {"name": "summarize", "description": "Summarize text",
                 "arguments": [{"name": "text",
                                "description": "The text to summarize",
                                "required": True}]}]}
        if method == "prompts/get":
            args = params.get("arguments", {}) or {}
            return {"messages": [
                {"role": "user",
                 "content": "Summarize: " + str(args.get("text", ""))}]}
        if method == "ping":
            return {}
        if method == "test/stats":
            return {"maxConcurrent": _MAX_CONCURRENT,
                    "maxPerConn": _MAX_PER_CONN,
                    "totalRequests": _TOTAL_REQ,
                    "toolsListRequests": _TOOLS_LIST_REQ,
                    "lastGetAuth": _LAST_GET_AUTH,
                    "lastPostAuth": _LAST_POST_AUTH}
        if method == "test/reset_stats":
            _MAX_PER_CONN = 0
            with _LOCK:
                _TOTAL_REQ = 0
                _TOOLS_LIST_REQ = 0
            _LAST_GET_AUTH = None
            _LAST_POST_AUTH = None
            return {}
        return _ERR

    def _send_json(self, obj, status=200):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("MCP-Session-Id", _SESSION)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def main():
    start_parent_watchdog()
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    if "--flaky" in sys.argv:
        idx = sys.argv.index("--flaky")
        if idx + 1 < len(sys.argv):
            global _FLAKY
            _FLAKY = int(sys.argv[idx + 1])
    if "--sleep" in sys.argv:
        idx = sys.argv.index("--sleep")
        if idx + 1 < len(sys.argv):
            global _SLEEP
            _SLEEP = float(sys.argv[idx + 1])
    server = ThreadingHTTPServer(("127.0.0.1", port), _Handler)
    print(server.server_address[1], flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
