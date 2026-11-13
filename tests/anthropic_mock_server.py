#!/usr/bin/env python3
"""Mock Anthropic Messages API server for tests/test_llm_anthropic.mojo.

Implements just enough of ``POST /v1/messages`` to exercise Nova's
``AnthropicProvider`` end to end over real HTTP:

- validates the ``x-api-key`` header (must equal ``test-key``); a bad
  key gets a 401 ``authentication_error`` JSON body
- non-streaming requests return a plain JSON message response
- streaming requests (``"stream": true``) return a full SSE sequence:
  ``message_start`` -> ``content_block_start`` -> three
  ``content_block_delta`` text frames -> ``content_block_stop`` ->
  ``message_delta`` (``end_turn``) -> ``message_stop``

The reply text echoes the last user message so tests can assert the
request/response round-trip (``Echo: <text>``).  Prints the bound port
on stdout for the test harness.

Usage: python3 anthropic_mock_server.py [port]
"""

import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from mock_watchdog import start_parent_watchdog

_API_KEY = "test-key"
_MODEL = "claude-sonnet-4"
_TEXT = "Hello from Anthropic mock!"


class _Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def _send(self, status, ctype, body):
        data = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _send_error(self, status, msg):
        payload = {
            "type": "error",
            "error": {"type": "api_error", "message": msg},
        }
        self._send(status, "application/json", json.dumps(payload))

    def do_POST(self):
        if self.path != "/v1/messages":
            self._send_error(404, f"unknown path {self.path}")
            return

        if self.headers.get("x-api-key") != _API_KEY:
            payload = {
                "type": "error",
                "error": {
                    "type": "authentication_error",
                    "message": "invalid x-api-key",
                },
            }
            self._send(401, "application/json", json.dumps(payload))
            return

        length = int(self.headers.get("Content-Length", 0) or 0)
        raw = self.rfile.read(length)
        try:
            body = json.loads(raw.decode("utf-8"))
        except Exception:
            self._send_error(400, "bad JSON body")
            return

        last_user = ""
        for m in body.get("messages", []):
            if m.get("role") == "user":
                last_user = str(m.get("content", ""))
        echo = "Echo: " + last_user if last_user else _TEXT

        if last_user == "CRLF-TRAILING":
            # CRLF frames, written in small flushed pieces (forces frames
            # to span reads), ending with an unterminated frame (no
            # trailing blank line) -- exercises the SSE framer's CRLF
            # boundary, reassembly and trailing flush.
            frames = [
                ("message_start",
                 {"type": "message_start",
                  "message": {"id": "msg_crlf", "type": "message",
                              "role": "assistant", "model": _MODEL,
                              "content": [],
                              "usage": {"input_tokens": 11,
                                        "output_tokens": 1}}}),
                ("content_block_delta",
                 {"type": "content_block_delta", "index": 0,
                  "delta": {"type": "text_delta", "text": "Hel"}}),
                ("content_block_delta",
                 {"type": "content_block_delta", "index": 0,
                  "delta": {"type": "text_delta", "text": "lo!"}}),
                ("message_delta",
                 {"type": "message_delta",
                  "delta": {"stop_reason": "end_turn", "stop_sequence": None},
                  "usage": {"output_tokens": 12}}),
                ("content_block_delta",
                 {"type": "content_block_delta", "index": 0,
                  "delta": {"type": "text_delta", "text": "?"}}),
            ]
            body_text = "".join(
                "event: {}\r\ndata: {}\r\n\r\n".format(ev, json.dumps(d))
                for ev, d in frames
            )
            body_text = body_text[:-2]  # last frame loses its blank line
            data = body_text.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            step = 37
            for off in range(0, len(data), step):
                self.wfile.write(data[off:off + step])
                self.wfile.flush()
                time.sleep(0.003)
            return

        if body.get("stream"):
            frames = [
                ("message_start",
                 {"type": "message_start",
                  "message": {"id": "msg_mock", "type": "message",
                              "role": "assistant", "model": _MODEL,
                              "content": [],
                              "usage": {"input_tokens": 11,
                                        "output_tokens": 1}}}),
                ("content_block_start",
                 {"type": "content_block_start", "index": 0,
                  "content_block": {"type": "text", "text": ""}}),
                ("content_block_delta",
                 {"type": "content_block_delta", "index": 0,
                  "delta": {"type": "text_delta", "text": echo}}),
                ("content_block_stop",
                 {"type": "content_block_stop", "index": 0}),
                ("message_delta",
                 {"type": "message_delta",
                  "delta": {"stop_reason": "end_turn", "stop_sequence": None},
                  "usage": {"output_tokens": 12}}),
                ("message_stop", {"type": "message_stop"}),
            ]
            sse = "".join(
                "event: {}\ndata: {}\n\n".format(ev, json.dumps(d))
                for ev, d in frames
            )
            self._send(200, "text/event-stream", sse)
            return

        payload = {
            "id": "msg_mock",
            "type": "message",
            "role": "assistant",
            "model": body.get("model", _MODEL),
            "content": [{"type": "text", "text": echo}],
            "stop_reason": "end_turn",
            "usage": {"input_tokens": 11, "output_tokens": 12},
        }
        self._send(200, "application/json", json.dumps(payload))

    def log_message(self, fmt, *args):  # silence request logging
        pass


def main():
    start_parent_watchdog()
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    server = ThreadingHTTPServer(("127.0.0.1", port), _Handler)
    print(server.server_address[1], flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
