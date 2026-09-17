"""Flaky HTTP endpoint for the outbound-client tests.

Prints the listening port on stdout (first line) and then serves:

* ``/flaky``     — 503 for the first two requests, 200 ``ok`` after that
* ``/always503`` — 503 forever
* ``/count``     — how many ``/flaky`` / ``/always503`` requests were served
* ``/reset``     — zero the counter

Kept in Python (``http.server``) because the point of the test is the
*caller's* retry behaviour, not the server's: what matters is that the
server can be made to fail a known number of times.
"""

import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

COUNTED = {"n": 0}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _send(self, status, body="", extra=None):
        payload = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(payload)))
        if extra:
            for name, value in extra.items():
                self.send_header(name, value)
        self.end_headers()
        self.wfile.write(payload)

    def _counted(self):
        COUNTED["n"] += 1

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/count":
            self._send(200, str(COUNTED["n"]))
            return
        if path == "/reset":
            COUNTED["n"] = 0
            self._send(200, "reset")
            return
        self._counted()
        if path == "/flaky":
            if COUNTED["n"] <= 2:
                self._send(503, "unavailable")
            else:
                self._send(200, "ok")
            return
        if path == "/always503":
            self._send(503, "unavailable")
            return
        self._send(404, "no such route")

    do_POST = do_GET


def main():
    srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    print(srv.server_address[1], flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()


if __name__ == "__main__":
    sys.exit(main())
