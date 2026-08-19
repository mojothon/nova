"""HTTPS test server for Nova (PLAN.md #14).

Built to a standalone binary by ``tests/run_tests.sh`` (section 53) and
exercised over real TLS by ``tests/test_https.py``.

Serves a minimal Nova app (no DB / routers) via
``Nova.run(ssl_certfile=..., ssl_keyfile=...)`` — the production entry
point for HTTPS — so the whole router + middleware pipeline is verified
over an encrypted connection.
"""

from flare.http import Response
from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http.responses import json, text
from nova.http.sse import SseChannel, SseEvent, background_sse_stream
from nova.http.streaming import StreamingResponse
from std.collections import List


def hello(req: NovaRequest) raises -> Response:
    """Plain-text root handler."""
    return text("Hello, Nova!")


def read_root(req: NovaRequest) raises -> Response:
    """JSON health-style handler."""
    return json('{"message": "Hello from Nova Framework!", "status": "success"}')


def echo(req: NovaRequest) raises -> Response:
    """Echo a JSON body back with its byte length (POST only)."""
    var body = req.body_text()
    return json(
        '{"echo": "pong", "length": ' + String(body.byte_length()) + "}"
    )


def _emit_sse_events(mut ch: SseChannel) raises:
    """Push three SSE events — each becomes its own DATA frame over h2."""
    ch.push(SseEvent.message("alpha"))
    ch.push(SseEvent.message("beta"))
    ch.push(SseEvent.message("gamma"))
    ch.close()


def sse_stream(req: NovaRequest) raises -> Response:
    """SSE stream over HTTP/2: multiple events, stream stays open."""
    return background_sse_stream(
        _emit_sse_events, content_type="text/event-stream"
    )


def chunked(req: NovaRequest) raises -> Response:
    """Chunked stream: several raw chunks (multiple DATA frames over h2)."""
    var chunks = List[String]()
    chunks.append("chunk-1\n")
    chunks.append("chunk-2\n")
    chunks.append("chunk-3\n")
    return StreamingResponse.from_iterable(chunks, content_type="text/plain")


def main() raises:
    var app = Nova()
    app.get("/", hello)
    app.get("/root", read_root)
    app.post("/echo", echo)
    app.get("/sse", sse_stream)
    app.get("/chunk", chunked)

    # Only reachable over HTTPS (TLS handshake required before any HTTP byte).
    app.run(
        host="127.0.0.1",
        port=8443,
        ssl_certfile="/tmp/nova_tls_cert.pem",
        ssl_keyfile="/tmp/nova_tls_key.pem",
    )
    print("Nova: [HTTPS test server] stopped.")
