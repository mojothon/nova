"""Standalone WebSocket server entry point.

Serves WS connections on port 9002 with an echo/chat/counter
handler selected by the client's first text message.

Run:  ``pixi run mojo run -I src src/ws_server.mojo``

Client test (websocat):
    websocat ws://127.0.0.1:9002
    > echo
    > hello
    < echo: hello
    > chat
    > hi there
    < [You]: hi there
    > counter
    > next
    < counter: 1

The server also accepts plain connections (no first-frame command)
and enters echo mode.
"""

from flare.ws import WsConnection, WsFrame, WsOpcode, WsCloseCode
from flare.net import SocketAddr
from nova.ws import run_ws_server


def dispatch_ws(mut conn: WsConnection) raises:
    """Route first text frame to a demo handler.

    Supported commands: ``echo``, ``chat``, ``counter``.
    Falls back to echo on unrecognized / missing command.
    """
    # Read the first frame as routing key
    var frame = conn.recv()

    if frame.opcode == WsOpcode.CLOSE:
        return
    if frame.opcode != WsOpcode.TEXT:
        conn.send_text("Send a text command: echo, chat, or counter")
        conn.close(WsCloseCode.POLICY_VIOLATION, "expected text")
        return

    var cmd = frame.text_payload()

    if cmd == "echo":
        _echo_loop(conn, "echo mode")
    elif cmd == "chat":
        _chat_loop(conn)
    elif cmd == "counter":
        _counter_loop(conn)
    else:
        conn.send_text("Unknown command '" + cmd
            + "'. Try: echo, chat, counter. Falling back to echo.")
        _echo_loop(conn, "fallback echo")


# ── Internal handlers ─────────────────────────────────────────────────────────


def _echo_loop(mut conn: WsConnection, mode: String) raises:
    """Echo text frames back to the client."""
    conn.send_text("Entered " + mode + ". Type a message:")
    while True:
        var frame = conn.recv()
        if frame.opcode == WsOpcode.CLOSE:
            break
        if frame.opcode == WsOpcode.TEXT:
            conn.send_text("echo: " + frame.text_payload())


def _chat_loop(mut conn: WsConnection) raises:
    """Simple chat — welcome message then echo."""
    conn.send_text("Welcome to Nova Chat! Type your message:")
    while True:
        var frame = conn.recv()
        if frame.opcode == WsOpcode.CLOSE:
            conn.send_text("Goodbye!")
            break
        if frame.opcode == WsOpcode.TEXT:
            conn.send_text("[You]: " + frame.text_payload())


def _counter_loop(mut conn: WsConnection) raises:
    """Incremental counter on each 'next' message."""
    var count = 1
    conn.send_text("Counter started at " + String(count)
        + ". Send 'next' or 'reset':")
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
                conn.send_text("unknown: '" + msg
                    + "'. Try 'next' or 'reset'.")


# ── Entry point ───────────────────────────────────────────────────────────────


def main() raises:
    """Start the WebSocket server on port 9002."""
    print("Nova WebSocket Server v0.3")
    print("Listening on ws://127.0.0.1:9002")
    print("Commands: echo, chat, counter")
    print("")
    run_ws_server(dispatch_ws, SocketAddr.localhost(9002))
