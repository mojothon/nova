#!/usr/bin/env python3
"""Webhook sink for the A2A pushNotification tests (test-only).

Records every POSTed webhook body and serves the log back as JSON so
the Mojo test can assert on what the A2A server pushed.  POSTs to any
path are recorded; ``GET /received`` returns ``[{"path": ..., "body":
...}, ...]`` and resets nothing (the test process reads it once).

Usage: python3 a2a_push_sink.py [port]   (prints the bound port to stdout)
"""

import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from mock_watchdog import start_parent_watchdog

RECEIVED = []


class _Sink(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        RECEIVED.append(
            {"path": self.path, "body": self.rfile.read(n).decode("utf-8")}
        )
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")

    def do_GET(self):
        if self.path == "/received":
            body = json.dumps(RECEIVED).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()


if __name__ == "__main__":
    start_parent_watchdog()
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    httpd = ThreadingHTTPServer(("127.0.0.1", port), _Sink)
    print(httpd.server_address[1], flush=True)
    httpd.serve_forever()
