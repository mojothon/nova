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
- ping -> {}
- test/sse -> SSE-framed response (exercises client SSE extraction)
- any other method -> JSON-RPC error -32601

Every JSON response carries a ``MCP-Session-Id: sess-123`` header so the
client's session-id capture/echo path is covered.

Usage: python3 mcp_mock_server.py [port]   (prints the bound port to stdout)
"""

import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

_ERR = object()

_PROTO = "2024-11-05"
_SESSION = "sess-123"


class _Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0) or 0)
        raw = self.rfile.read(length).decode("utf-8")
        try:
            req = json.loads(raw)
        except Exception:
            self._send_json({"jsonrpc": "2.0", "id": None,
                             "error": {"code": -32700, "message": "Parse error"}})
            return

        method = req.get("method", "")
        if "id" not in req:
            # JSON-RPC notification
            self.send_response(202)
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
        if method == "initialize":
            return {"protocolVersion": _PROTO,
                    "serverInfo": {"name": "MockServer", "version": "2.0"},
                    "capabilities": {"tools": {}, "resources": {}}}
        if method == "tools/list":
            return {"tools": [
                {"name": "greet", "description": "Greet a user",
                 "inputSchema": {"type": "object",
                                 "properties": {"name": {"type": "string"}}}},
                {"name": "add", "description": "Add two integers",
                 "inputSchema": {"type": "object"}},
            ]}
        if method == "tools/call":
            name = params.get("name", "")
            args = params.get("arguments", {}) or {}
            if name == "greet":
                return {"content": [{"type": "text",
                                     "text": "Hello, " + str(args.get("name", "World")) + "!"}]}
            if name == "add":
                a = args.get("a", 0) or 0
                b = args.get("b", 0) or 0
                return {"content": [{"type": "text", "text": str(a + b)}]}
            return {"content": [{"type": "text", "text": "unknown tool"}], "isError": True}
        if method == "resources/list":
            return {"resources": [
                {"uri": "file:///readme", "name": "README",
                 "description": "The readme"}]}
        if method == "resources/read":
            return {"contents": [
                {"uri": params.get("uri", ""), "mimeType": "text/plain",
                 "text": "resource body"}]}
        if method == "ping":
            return {}
        return _ERR

    def _send_json(self, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("MCP-Session-Id", _SESSION)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    server = HTTPServer(("127.0.0.1", port), _Handler)
    print(server.server_address[1], flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
