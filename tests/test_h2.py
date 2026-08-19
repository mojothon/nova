#!/usr/bin/env python3
"""Nova HTTP/2 (RFC 9113) integration tests over TLS (PLAN.md #15).

The server negotiates ``h2`` via ALPN on the same port as HTTP/1.1
(``tests/https_server.mojo`` + ``tests/run_tests.sh`` section 53).

Prerequisites:
    /tmp/nova_https_test must be running on 127.0.0.1:8443 with a
    self-signed cert at /tmp/nova_tls_cert.pem + /tmp/nova_tls_key.pem.

Usage:
    python3 tests/test_h2.py

Exit codes:
    0 — all tests passed
    1 — one or more tests failed
"""

import socket
import ssl
import sys

import h2.config
import h2.connection
import h2.events

HOST = "127.0.0.1"
PORT = 8443

OK = 0
FAIL = 0


def check(name: str, cond: bool, detail: str = "") -> None:
    global OK, FAIL
    if cond:
        OK += 1
        print(f"  PASS  {name}")
    else:
        FAIL += 1
        print(f"  FAIL  {name}  {detail}")


def connect() -> ssl.SSLSocket:
    """TLS socket with ALPN pinned to h2."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    ctx.set_alpn_protocols(["h2"])
    raw = socket.create_connection((HOST, PORT), timeout=10)
    tls = ctx.wrap_socket(raw, server_hostname=HOST)
    if tls.selected_alpn_protocol() != "h2":
        tls.close()
        raise AssertionError(f"ALPN negotiated {tls.selected_alpn_protocol()!r}, want 'h2'")
    return tls


class H2Client:
    """Minimal h2 client: send a request, collect the response."""

    def __init__(self, tls: ssl.SSLSocket) -> None:
        self.tls = tls
        self.conn = h2.connection.H2Connection(
            config=h2.config.H2Configuration(client_side=True, header_encoding="utf-8")
        )
        self.conn.initiate_connection()
        self.tls.sendall(self.conn.data_to_send())
        self.streams: dict[int, dict] = {}
        self.data_frames: dict[int, int] = {}  # DATA-frame count per stream
        self._sid = -1  # first client stream id must be 1 (odd)

    def next_sid(self) -> int:
        self._sid += 2  # 1, 3, 5, ... — client-initiated streams are odd
        return self._sid

    def _process(self, data: bytes) -> None:
        """Feed one recv chunk to the h2 state machine and flush its outbox."""
        events = self.conn.receive_data(data)
        for event in events:
            self._on_event(event)
        out = self.conn.data_to_send()
        if out:
            self.tls.sendall(out)

    def _pump(self, timeout: float = 10.0) -> None:
        """Read + process inbound frames until the socket buffer is dry.

        A server response can arrive split across several TCP segments
        (e.g. its initial SETTINGS first, then the response frames), so
        after the first blocking read we drain with a short timeout and
        return once no more bytes are buffered.
        """
        self.tls.settimeout(timeout)
        data = self.tls.recv(65535)
        if not data:
            raise AssertionError("connection closed by server mid-exchange")
        self._process(data)
        # Drain any remaining buffered bytes with a short timeout.
        self.tls.settimeout(0.2)
        try:
            while True:
                more = self.tls.recv(65535)
                if not more:
                    return
                self._process(more)
        except (socket.timeout, BlockingIOError):
            return

    def _on_event(self, event: h2.events.Event) -> None:
        if isinstance(event, h2.events.ResponseReceived):
            self.streams.setdefault(event.stream_id, {"status": None, "headers": {}, "body": b"", "done": False})
            for name, value in event.headers:
                if name == ":status":
                    self.streams[event.stream_id]["status"] = int(value)
                else:
                    self.streams[event.stream_id]["headers"][name] = value
        elif isinstance(event, h2.events.DataReceived):
            self.streams.setdefault(event.stream_id, {"status": None, "headers": {}, "body": b"", "done": False})
            self.streams[event.stream_id]["body"] += event.data
            self.data_frames[event.stream_id] = self.data_frames.get(event.stream_id, 0) + 1
            self.conn.acknowledge_received_data(event.flow_controlled_length, event.stream_id)
        elif isinstance(event, h2.events.StreamEnded):
            self.streams.setdefault(event.stream_id, {"status": None, "headers": {}, "body": b"", "done": False})
            self.streams[event.stream_id]["done"] = True

    def request(self, method: str, path: str, body: bytes = b"", sid: int | None = None) -> dict:
        """Send one request (end_stream immediately) and wait for its response."""
        sid = sid if sid is not None else self.next_sid()
        headers = [
            (":method", method),
            (":scheme", "https"),
            (":authority", f"{HOST}:{PORT}"),
            (":path", path),
        ]
        self.conn.send_headers(sid, headers)
        if body:
            self.conn.send_data(sid, body, end_stream=True)
        else:
            self.conn.end_stream(sid)
        self.tls.sendall(self.conn.data_to_send())
        self._pump()
        if sid not in self.streams:
            raise AssertionError(f"no response received for stream {sid}")
        return self.streams[sid]

    def close(self) -> None:
        self.conn.close_connection()
        try:
            self.tls.sendall(self.conn.data_to_send())
        except OSError:
            pass
        self.tls.close()


def main() -> int:
    # ── 1. Basic GET over h2 ──────────────────────────────────────────────
    print("--- h2 basic GET ---")
    c = H2Client(connect())
    r = c.request("GET", "/")
    check("GET / status 200", r["status"] == 200, f"status={r['status']}")
    check("GET / body", r["body"].decode() == "Hello, Nova!", f"body={r['body']!r}")
    check("GET / stream ended", r["done"], "END_STREAM not seen")
    c.close()

    # ── 2. JSON route ─────────────────────────────────────────────────────
    print("--- h2 JSON route ---")
    c = H2Client(connect())
    r = c.request("GET", "/root")
    body = r["body"].decode()
    check("GET /root status 200", r["status"] == 200, f"status={r['status']}")
    check(
        "GET /root JSON body",
        '"message": "Hello from Nova Framework!"' in body and '"status": "success"' in body,
        f"body={body!r}",
    )
    c.close()

    # ── 3. POST with DATA body ────────────────────────────────────────────
    print("--- h2 POST ---")
    c = H2Client(connect())
    payload = '{"hello": "world"}'
    r = c.request("POST", "/echo", body=payload.encode())
    body = r["body"].decode()
    check("POST /echo status 200", r["status"] == 200, f"status={r['status']}")
    check(
        "POST /echo reflects body",
        '"echo": "pong"' in body and '"length": 18' in body,
        f"body={body!r}",
    )
    c.close()

    # ── 4. Unknown route → 404 ────────────────────────────────────────────
    print("--- h2 404 ---")
    c = H2Client(connect())
    r = c.request("GET", "/definitely/not/here")
    check("GET unknown status 404", r["status"] == 404, f"status={r['status']}")
    c.close()

    # ── 5. Sequential requests on one connection (keep-alive) ────────────
    print("--- h2 sequential requests, one connection ---")
    c = H2Client(connect())
    r1 = c.request("GET", "/")
    r2 = c.request("GET", "/root")
    check("two sequential requests both 200", r1["status"] == 200 and r2["status"] == 200)
    check(
        "second response is JSON route",
        '"Hello from Nova Framework!"' in r2["body"].decode(),
    )
    c.close()

    # ── 6. Multiplexing: concurrent streams interleaved ───────────────────
    print("--- h2 multiplexed streams ---")
    c = H2Client(connect())
    s3 = c.next_sid()
    s5 = c.next_sid()
    s7 = c.next_sid()
    c.conn.send_headers(s3, [(":method", "GET"), (":scheme", "https"), (":authority", f"{HOST}:{PORT}"), (":path", "/")])
    c.conn.end_stream(s3)
    c.conn.send_headers(s5, [(":method", "GET"), (":scheme", "https"), (":authority", f"{HOST}:{PORT}"), (":path", "/root")])
    c.conn.end_stream(s5)
    c.conn.send_headers(s7, [(":method", "GET"), (":scheme", "https"), (":authority", f"{HOST}:{PORT}"), (":path", "/nope")])
    c.conn.end_stream(s7)
    c.tls.sendall(c.conn.data_to_send())
    c._pump()
    check("stream 3 (/) 200", c.streams.get(s3, {}).get("status") == 200, f"{c.streams.get(s3)}")
    check(
        "stream 5 (/root) JSON",
        c.streams.get(s5, {}).get("status") == 200
        and '"Hello from Nova Framework!"' in c.streams.get(s5, {}).get("body", b"").decode(),
        f"{c.streams.get(s5)}",
    )
    check("stream 7 (/nope) 404", c.streams.get(s7, {}).get("status") == 404, f"{c.streams.get(s7)}")
    c.close()

    # ── 7. Streaming: chunked body arrives as multiple DATA frames ───────
    print("--- h2 streaming: chunked body (multiple DATA frames) ---")
    c = H2Client(connect())
    r = c.request("GET", "/chunk")
    body = r["body"].decode()
    check("GET /chunk status 200", r["status"] == 200, f"status={r['status']}")
    check(
        "GET /chunk content-type",
        r["headers"].get("content-type", "").startswith("text/plain"),
        f"content-type={r['headers'].get('content-type')}",
    )
    check(
        "GET /chunk body assembled in order",
        body == "chunk-1\nchunk-2\nchunk-3\n",
        f"body={body!r}",
    )
    check(
        "GET /chunk multiple DATA frames",
        c.data_frames.get(c._sid, 0) >= 3,
        f"data_frames={c.data_frames.get(c._sid)}",
    )
    check("GET /chunk stream ended", r["done"], "END_STREAM not seen")
    c.close()

    # ── 8. Streaming: SSE events over h2 ─────────────────────────────────
    print("--- h2 streaming: SSE ---")
    c = H2Client(connect())
    r = c.request("GET", "/sse")
    body = r["body"].decode()
    check("GET /sse status 200", r["status"] == 200, f"status={r['status']}")
    check(
        "GET /sse content-type",
        r["headers"].get("content-type", "").startswith("text/event-stream"),
        f"content-type={r['headers'].get('content-type')}",
    )
    check("GET /sse has alpha", "alpha" in body, f"body={body!r}")
    check("GET /sse has beta", "beta" in body, f"body={body!r}")
    check("GET /sse has gamma", "gamma" in body, f"body={body!r}")
    check(
        "GET /sse multiple DATA frames",
        c.data_frames.get(c._sid, 0) >= 3,
        f"data_frames={c.data_frames.get(c._sid)}",
    )
    check("GET /sse stream ended", r["done"], "END_STREAM not seen")
    c.close()

    # ── Summary ───────────────────────────────────────────────────────────
    print(f"\nHTTP/2 results: {OK} passed, {FAIL} failed")
    return 0 if FAIL == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
