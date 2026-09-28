"""Nova WebSocket application — ergonomic entry points for Flare WS.

Flare's ``WsServer`` accepts a thin function pointer
``def(mut WsConnection) raises thin -> None`` as its handler.
Nova adds:

- ``NovaWsApp`` — a standalone WS server struct that holds config
  (logger, port, workers) and a handler (function pointer).
- ``run_ws_server(handler, addr)`` / ``run_ws_server_multicore(handler, addr, n)`` —
  one-liner helpers for starting a WS server inline in ``main()``.

Example — simple echo server:

    from nova.ws import run_ws_server, WsOpcode, WsCloseCode
    from flare.net import SocketAddr

    def echo(mut conn: WsConnection) raises:
        while True:
            var frame = conn.recv()
            if frame.opcode == WsOpcode.CLOSE:
                break
            conn.send_text("echo: " + frame.text_payload())

    def main() raises:
        run_ws_server(echo, SocketAddr.unspecified(9002))

For multi-endpoint routing, use the handler as a dispatcher based on
the first text frame (command pattern) — see ``app/controllers/ws.mojo``
for a ``dispatch_ws`` example.
"""

from flare.ws import WsConnection, WsFrame, WsOpcode, WsCloseCode
from flare.ws import WsServer, WsHandler
from flare.net import SocketAddr

from nova.utils.logging import Logger, LOG_LEVEL_INFO


# ── Convenience helpers ───────────────────────────────────────────────────────


def run_ws_server(
    handler: def(mut WsConnection) raises thin -> None,
    addr: SocketAddr,
) raises:
    """Start a single-threaded WebSocket server on *addr*.

    Blocks forever — runs a ``while True`` accept loop.
    For multi-worker mode, use ``run_ws_server_multicore()``.

    Args:
        handler: Thin function ``def(mut WsConnection) raises``.
        addr: Local address to bind.
    """
    var logger = Logger("NovaWS", LOG_LEVEL_INFO)
    logger.info("WebSocket server starting on port "
        + String(Int(addr.port)))
    var server = WsServer.bind(addr)
    server.serve(handler)


def run_ws_server_multicore(
    handler: def(mut WsConnection) raises thin -> None,
    addr: SocketAddr,
    num_workers: Int,
) raises:
    """Start a multi-worker WebSocket server on *addr*.

    Uses ``SO_REUSEPORT`` for kernel-level load balancing.
    Blocks forever.

    Args:
        handler: Thin function ``def(mut WsConnection) raises``.
        addr: Local address to bind.
        num_workers: Worker thread count (1-256).
    """
    var logger = Logger("NovaWS", LOG_LEVEL_INFO)
    logger.info("WebSocket server starting on port "
        + String(Int(addr.port))
        + " with "
        + String(num_workers)
        + " workers")
    var server = WsServer.bind(addr)
    server.serve(handler, num_workers)
