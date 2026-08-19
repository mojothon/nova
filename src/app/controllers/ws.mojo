"""WebSocket demo controllers — showcase real-time communication.

Patterns demonstrated:
- Echo server (round-trip text back to client)
- Chat room (broadcast to all connected clients)
- Simple counter (server-push incremental updates)

These controllers use ``WsConnection`` directly (raw Flare API).
For command-based routing, use ``NovaWsRouter`` in ``app.mojo``.

Usage with ``NovaWsApp``:

    from nova.ws import NovaWsApp, WsOpcode, WsCloseCode
    from nova.net import SocketAddr
    from app.controllers.ws import echo_handler, chat_handler

    def main() raises:
        var app = NovaWsApp()
        app.on_connect(echo_handler)
        app.run(SocketAddr("0.0.0.0", 9002))
"""

from flare.ws import WsConnection, WsFrame, WsOpcode, WsCloseCode


def echo_handler(mut conn: WsConnection) raises:
    """Simple echo WebSocket handler.

    Reads text frames from the client and echoes them back prefixed
    with ``"echo: "``. Responds to PING with implicit PONG (handled
    by ``conn.recv()``). Exits on CLOSE frame.

    To test (command line):

        websocat ws://127.0.0.1:9002
        > hello
        < echo: hello
    """
    while True:
        var frame = conn.recv()
        if frame.opcode == WsOpcode.CLOSE:
            break
        if frame.opcode == WsOpcode.TEXT:
            var msg = frame.text_payload()
            conn.send_text("echo: " + msg)
        elif frame.opcode == WsOpcode.BINARY:
            # Echo binary data as-is
            var payload = frame.payload^
            conn.send_binary(payload)


def chat_handler(mut conn: WsConnection) raises:
    """Basic chat handler — sends a welcome message then echoes.

    Sends:
        1. A welcome message on connect.
        2. Echoes all subsequent text messages.

    To test:

        websocat ws://127.0.0.1:9002
        < Welcome to Nova Chat! Type your message:
        > Hello everyone
        < [You]: Hello everyone
    """
    conn.send_text("Welcome to Nova Chat! Type your message:")

    while True:
        var frame = conn.recv()
        if frame.opcode == WsOpcode.CLOSE:
            conn.send_text("Goodbye!")
            break
        if frame.opcode == WsOpcode.TEXT:
            var msg = frame.text_payload()
            conn.send_text("[You]: " + msg)


def counter_handler(mut conn: WsConnection) raises:
    """Server-push counter — sends incrementing numbers every frame.

    Reads text from client (ignored), sends back ``"counter: N"``
    with an incrementing counter. Demonstrates server-push pattern.

    The counter starts at 1 and increments on each message received.
    Client sends "next" to request the next value.

    To test:

        websocat ws://127.0.0.1:9002
        > next
        < counter: 1
        > next
        < counter: 2
    """
    var count = 1
    conn.send_text("Counter started at " + String(count) + ". Send 'next' to advance.")

    while True:
        var frame = conn.recv()
        if frame.opcode == WsOpcode.CLOSE:
            break
        if frame.opcode == WsOpcode.TEXT:
            var msg = frame.text_payload()
            if "next" in msg:
                count += 1
                conn.send_text("counter: " + String(count))
            elif "reset" in msg:
                count = 0
                conn.send_text("counter reset to 0")
            else:
                conn.send_text(
                    "unknown command: " + msg
                    + ". Try 'next' or 'reset'."
                )
