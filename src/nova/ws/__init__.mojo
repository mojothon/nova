"""Nova WebSocket layer — ergonomic wrappers over Flare's ``flare.ws``.

Flare provides a full RFC 6455 WebSocket implementation (text/binary
frames, ping/pong, masking, close handshake, multi-worker support,
TLS, HTTP/2 WS, per-message-deflate).

Nova adds convenience entry points:
- ``run_ws_server(handler, addr)`` — single-threaded WS server.
- ``run_ws_server_multicore(handler, addr, n)`` — multi-worker.

And re-exports all Flare WS types for single-import convenience.

Example — echo server:

    from nova.ws import run_ws_server, WsConnection, WsOpcode, WsCloseCode
    from nova.net import SocketAddr

    def echo(mut conn: WsConnection) raises:
        while True:
            var frame = conn.recv()
            if frame.opcode == WsOpcode.CLOSE:
                break
            conn.send_text("echo: " + frame.text_payload())

    def main() raises:
        run_ws_server(echo, SocketAddr.unspecified(9002))

Re-exports from ``flare.ws``:
    ``WsConnection``, ``WsFrame``, ``WsOpcode``, ``WsCloseCode``,
    ``WsServer``, ``WsHandler``, ``WsClient``, ``WsMessage``,
    ``WsHandshakeError``, ``WsProtocolError``.
"""

from flare.ws import (
    WsConnection,
    WsFrame,
    WsOpcode,
    WsCloseCode,
    WsServer,
    WsHandler,
    WsClient,
    WsMessage,
    WsHandshakeError,
    WsProtocolError,
)

from .app import (
    run_ws_server,
    run_ws_server_multicore,
)

from .room import (
    WsRoom,
    broadcast_to_room,
)
