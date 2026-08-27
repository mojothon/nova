"""HTTP/3 test server for Nova (PLAN.md P2-2).

Built to a standalone binary by ``tests/run_tests.sh`` (section 65) and
exercised over real QUIC by ``tests/test_h3.mojo`` (flare's native H3
client with a pinned CA bundle).

Serves the same minimal Nova app over both HTTPS (TCP/TLS on 8443) and
HTTP/3 (UDP/QUIC on 8443) via ``Nova.run(..., http3=True)`` — the two
transports share one ``NovaAppHandler`` through an ``ArcPointer``.
"""

from flare.http import Response
from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http.responses import json, text


def hello(req: NovaRequest) raises -> Response:
    """Plain-text root handler."""
    return text("Hello, Nova!")


def read_root(req: NovaRequest) raises -> Response:
    """JSON handler."""
    return json('{"message": "Hello from Nova Framework!", "status": "success"}')


def echo(req: NovaRequest) raises -> Response:
    """Echo a JSON body back with its byte length (POST only)."""
    var body = req.body_text()
    return json(
        '{"echo": "pong", "length": ' + String(body.byte_length()) + "}"
    )


def main() raises:
    var app = Nova()
    app.get("/", hello)
    app.get("/root", read_root)
    app.post("/echo", echo)

    # TCP/TLS (8443) and UDP/QUIC (8443) share one handler. The cert is
    # signed by the test CA with SAN DNS:localhost,IP:127.0.0.1 so the
    # flare client's REQUIRED verification (ca_bundle) can validate it.
    app.run(
        host="127.0.0.1",
        port=8443,
        ssl_certfile="/tmp/nova_h3_cert.pem",
        ssl_keyfile="/tmp/nova_h3_key.pem",
        http3=True,
    )
    print("Nova: [HTTP/3 test server] stopped.")
