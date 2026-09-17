"""Plaintext test server for cleartext HTTP/2 (h2c).

Built to a standalone binary by ``tests/run_tests.sh`` (section 98) and
exercised by ``tests/test_h2c.py``. It serves the same minimal Nova app
as ``https_server.mojo`` but **without TLS**, so the cleartext half of
the protocol matrix in ``docs/http3.md`` has something to talk to:

* h2c by prior knowledge (RFC 9113 §3.4) — the client sends the
  24-byte preface straight away, no upgrade handshake;
* HTTP/1.1 on the same port (the fallback every deployment has).
"""

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import json, text


def hello(req: NovaRequest) raises -> Response:
    """Plain-text root handler."""
    return text("Hello, Nova!")


def read_root(req: NovaRequest) raises -> Response:
    """JSON handler — proves the router (not just the reactor) is reached."""
    return json('{"message": "Hello from Nova Framework!", "status": "success"}')


def slow(req: NovaRequest) raises -> Response:
    """A second route used to exercise two concurrent h2 streams."""
    return text("second")


def main() raises:
    var app = Nova()
    app.get("/", hello)
    app.get("/root", read_root)
    app.get("/second", slow)
    app.run(host="127.0.0.1", port=8099)
