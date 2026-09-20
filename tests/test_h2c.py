"""HTTP/2 cleartext (h2c) end-to-end against ``tests/h2c_server.mojo``.

The TLS half of HTTP/2 is covered by ``test_h2.py`` (ALPN ``h2``). This
file pins the **cleartext** half of the protocol matrix in
``docs/http3.md``, which is what UDP-443-blocked deployments fall back
to:

* h2c by prior knowledge (RFC 9113 §3.4) works, and really multiplexes —
  two concurrent streams on one connection;
* the ``Upgrade: h2c`` handshake (RFC 7540 §3.2) works too: ``101``, then
  the request is answered over HTTP/2 on stream 1.

That second bullet used to be pinned the other way round — "not accepted,
the server answers HTTP/1.1 200" — and it was wrong. The case built its
``HTTP2-Settings`` header from a whole SETTINGS frame, but §3.2.1 wants the
SETTINGS **payload** base64url'd, without the frame header; a server must
ignore an upgrade it cannot honour, so the malformed probe got a 200 and
the case read that as a missing feature. Corrected 2026-09-20: the case
now sends a well-formed payload and asserts the 101, and keeps the
malformed one as the control that a bad upgrade is ignored rather than
half-honoured.
"""

import base64
import socket
import sys

import h2.config
import h2.connection
import h2.events

HOST = "127.0.0.1"
PORT = 8099
FAILURES = []


def check(name: str, cond: bool, detail: str = "") -> None:
    if cond:
        print(f"  PASS  {name}")
    else:
        print(f"  FAIL  {name}  {detail}")
        FAILURES.append(name)


class H2cClient:
    """Minimal h2c client: prior knowledge, then request/response."""

    def __init__(self, timeout: float = 5.0) -> None:
        self.sock = socket.create_connection((HOST, PORT), timeout=timeout)
        cfg = h2.config.H2Configuration(client_side=True, header_encoding="utf-8")
        self.conn = h2.connection.H2Connection(config=cfg)
        self.conn.initiate_connection()
        self.sock.sendall(self.conn.data_to_send())
        self.timeout = timeout

    def _pump(self) -> list:
        self.sock.settimeout(self.timeout)
        data = self.sock.recv(65536)
        if not data:
            return []
        return self.conn.receive_data(data)

    def get(self, path: str, stream_id: int = 1, end: bool = True) -> None:
        self.conn.send_headers(
            stream_id,
            [
                (":method", "GET"),
                (":authority", f"{HOST}:{PORT}"),
                (":scheme", "http"),
                (":path", path),
            ],
            end_stream=end,
        )
        self.sock.sendall(self.conn.data_to_send())

    def collect(self, want_streams: int) -> dict:
        """Drain until every wanted stream has a status (body optional)."""
        out: dict = {}
        for _ in range(12):
            for event in self._pump():
                if isinstance(event, h2.events.ResponseReceived):
                    headers = dict(event.headers)
                    out[event.stream_id] = {
                        "status": headers.get(":status"),
                        "body": b"",
                    }
                elif isinstance(event, h2.events.DataReceived):
                    slot = out.setdefault(
                        event.stream_id, {"status": None, "body": b""}
                    )
                    slot["body"] += event.data
                    self.conn.acknowledge_received_data(
                        event.flow_controlled_length, event.stream_id
                    )
                elif isinstance(event, h2.events.StreamEnded):
                    out.setdefault(
                        event.stream_id, {"status": None, "body": b""}
                    )
            self.sock.sendall(self.conn.data_to_send())
            done = [
                sid
                for sid in want_streams
                if out.get(sid, {}).get("status") is not None
                and out[sid].get("body")
            ]
            if len(done) == len(want_streams):
                break
        return out

    def close(self) -> None:
        try:
            self.conn.close_connection()
            self.sock.sendall(self.conn.data_to_send())
        except OSError:
            pass
        self.sock.close()


def case_prior_knowledge_get() -> None:
    print("--- h2c prior knowledge: GET / ---")
    c = H2cClient()
    c.get("/")
    res = c.collect([1]).get(1, {})
    check("status 200", res.get("status") == "200", f"status={res.get('status')}")
    check(
        "body reaches the router",
        res.get("body") == b"Hello, Nova!",
        f"body={res.get('body')!r}",
    )
    c.close()


def case_prior_knowledge_json() -> None:
    print("--- h2c prior knowledge: JSON route ---")
    c = H2cClient()
    c.get("/root")
    res = c.collect([1]).get(1, {})
    body = res.get("body", b"").decode()
    check("status 200", res.get("status") == "200", f"status={res.get('status')}")
    check(
        "json body",
        '"status": "success"' in body,
        f"body={body!r}",
    )
    c.close()


def case_multiplexing() -> None:
    """Two streams in flight on one connection — the point of h2."""
    print("--- h2c multiplexing: two concurrent streams ---")
    c = H2cClient()
    c.get("/", stream_id=1)
    c.get("/second", stream_id=3)
    res = c.collect([1, 3])
    check(
        "stream 1 answered",
        res.get(1, {}).get("body") == b"Hello, Nova!",
        f"got={res.get(1)}",
    )
    check(
        "stream 3 answered on the same connection",
        res.get(3, {}).get("body") == b"second",
        f"got={res.get(3)}",
    )
    c.close()


def _upgrade_request(payload: str) -> bytes:
    """An HTTP/1.1 request asking to switch to h2c, with *payload* as sent."""
    return (
        "GET / HTTP/1.1\r\n"
        f"Host: {HOST}:{PORT}\r\n"
        "Connection: Upgrade, HTTP2-Settings\r\n"
        "Upgrade: h2c\r\n"
        f"HTTP2-Settings: {payload}\r\n"
        "\r\n"
    ).encode()


def _upgrade_exchange(payload: str) -> bytes:
    """Send an upgrade request and read the reply plus whatever follows it."""
    sock = socket.create_connection((HOST, PORT), timeout=5.0)
    sock.sendall(_upgrade_request(payload))
    sock.settimeout(5.0)
    head = b""
    try:
        while b"\r\n\r\n" not in head:
            chunk = sock.recv(4096)
            if not chunk:
                break
            head += chunk
        sock.settimeout(0.6)
        try:
            head += sock.recv(4096)
        except socket.timeout:
            pass
    except socket.timeout:
        pass
    sock.close()
    return head


def case_upgrade_is_accepted() -> None:
    """``Upgrade: h2c`` is answered 101 — both cleartext entrances work.

    ``HTTP2-Settings`` carries the **SETTINGS payload** — the frame body,
    base64url'd, without the 9-byte frame header (RFC 7540 §3.2.1). An
    earlier version of this case sent a whole SETTINGS frame instead, and
    the server answered ``HTTP/1.1 200`` — which is what a peer is
    required to do with an upgrade it cannot honour. The case read that
    as "the server does not accept upgrades" and the gap list repeated it;
    what was actually broken was the probe. So this now pins both halves:
    a well-formed upgrade is taken, and a malformed one is ignored rather
    than half-honoured.
    """
    print("--- Upgrade: h2c is accepted (and a malformed one is ignored) ---")
    # A payload: two settings, no frame header. 0x0003 max concurrent
    # streams = 100, 0x0004 initial window = 65535.
    valid = base64.urlsafe_b64encode(
        b"\x00\x03\x00\x00\x00\x64\x00\x04\x00\x00\xff\xff"
    ).decode().rstrip("=")
    head = _upgrade_exchange(valid)
    status_line = head.split(b"\r\n")[0].decode(errors="replace")
    check(
        "101 Switching Protocols",
        "101" in status_line,
        f"status line={status_line!r}",
    )
    check(
        "the reply names the protocol it switched to",
        b"upgrade: h2c" in head.lower(),
        f"head={head[:160]!r}",
    )
    # Past the blank line the connection already speaks HTTP/2: the
    # server's own SETTINGS frame (type 0x04 at byte 3 of the header).
    after = head.split(b"\r\n\r\n", 1)[1] if b"\r\n\r\n" in head else b""
    check(
        "…and what follows is an HTTP/2 SETTINGS frame",
        len(after) >= 4 and after[3] == 0x04,
        f"bytes after the blank line={after[:16]!r}",
    )

    # Control: a whole SETTINGS frame (header included) is not a payload,
    # so the upgrade is ignored and the request is served as HTTP/1.1.
    malformed = base64.urlsafe_b64encode(
        b"\x00\x00\x00\x04\x00\x00\x00\x00\x00"
    ).decode().rstrip("=")
    head = _upgrade_exchange(malformed)
    status_line = head.split(b"\r\n")[0].decode(errors="replace")
    check(
        "a malformed HTTP2-Settings is ignored, not half-honoured",
        status_line.startswith("HTTP/1.1 200"),
        f"status line={status_line!r}",
    )


def case_upgrade_serves_the_request() -> None:
    """The original request is answered on h2 stream 1 after the upgrade.

    101 is only half the handshake: the request that carried it is still
    owed a response, and it must come back as HTTP/2 on stream 1.
    """
    print("--- the upgraded request is answered over HTTP/2 ---")
    cfg = h2.config.H2Configuration(client_side=True, header_encoding="utf-8")
    conn = h2.connection.H2Connection(config=cfg)
    # h2 merges its own defaults into the payload and hands back the
    # base64url bytes to put in the header — decode before interpolating,
    # or the header reads "b'…'" and the server is right to ignore it.
    settings_payload = conn.initiate_upgrade_connection(
        b"\x00\x03\x00\x00\x00\x64\x00\x04\x00\x00\xff\xff"
    ).decode()
    sock = socket.create_connection((HOST, PORT), timeout=5.0)
    sock.sendall(_upgrade_request(settings_payload))
    sock.settimeout(5.0)
    head = b""
    try:
        while b"\r\n\r\n" not in head:
            chunk = sock.recv(4096)
            if not chunk:
                break
            head += chunk
    except socket.timeout:
        pass
    status_line = head.split(b"\r\n")[0].decode(errors="replace")
    check(
        "the upgrade is answered 101",
        "101" in status_line,
        f"status line={status_line!r}",
    )
    # The upgrade already spent stream 1 on the request that carried it —
    # the client owes the preface, and the server owes stream 1's response.
    leftover = head.split(b"\r\n\r\n", 1)[1] if b"\r\n\r\n" in head else b""
    events = conn.receive_data(leftover)
    sock.sendall(conn.data_to_send())

    status = ""
    body = b""
    try:
        for _ in range(12):
            chunk = sock.recv(65536)
            if not chunk:
                break
            for event in conn.receive_data(chunk):
                if isinstance(event, h2.events.ResponseReceived):
                    headers = dict(event.headers)
                    status = headers.get(":status", "")
                elif isinstance(event, h2.events.DataReceived):
                    body += event.data
                    conn.acknowledge_received_data(
                        event.flow_controlled_length, event.stream_id
                    )
            sock.sendall(conn.data_to_send())
            if status:
                break
    except socket.timeout:
        pass
    sock.close()
    check(
        "the request that carried the upgrade is answered 200 on stream 1",
        status == "200",
        f"status={status!r} events={len(events)}",
    )
    check(
        "…with the body the router produced",
        body == b"Hello, Nova!",
        f"body={body!r}",
    )


def case_h1_still_works() -> None:
    """The same port still speaks HTTP/1.1 — the universal fallback."""
    print("--- HTTP/1.1 on the same port ---")
    sock = socket.create_connection((HOST, PORT), timeout=5.0)
    sock.sendall(
        b"GET / HTTP/1.1\r\nHost: " + HOST.encode() + b"\r\nConnection: close\r\n\r\n"
    )
    sock.settimeout(5.0)
    buf = b""
    try:
        while True:
            chunk = sock.recv(4096)
            if not chunk:
                break
            buf += chunk
    except socket.timeout:
        pass
    sock.close()
    check(
        "h1 still served",
        buf.startswith(b"HTTP/1.1 200") and b"Hello, Nova!" in buf,
        f"head={buf[:60]!r}",
    )


def main() -> int:
    case_prior_knowledge_get()
    case_prior_knowledge_json()
    case_multiplexing()
    case_upgrade_is_accepted()
    case_upgrade_serves_the_request()
    case_h1_still_works()
    print()
    print(f"h2c results: {len(FAILURES)} failed")
    if FAILURES:
        for name in FAILURES:
            print(f"  - {name}")
        return 1
    print("ALL H2C CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
