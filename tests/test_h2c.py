"""HTTP/2 cleartext (h2c) end-to-end against ``tests/h2c_server.mojo``.

The TLS half of HTTP/2 is covered by ``test_h2.py`` (ALPN ``h2``). This
file pins the **cleartext** half of the protocol matrix in
``docs/http3.md``, which is what UDP-443-blocked deployments fall back
to:

* h2c by prior knowledge (RFC 9113 §3.4) works, and really multiplexes —
  two concurrent streams on one connection;
* the ``Upgrade: h2c`` handshake (RFC 7540 §3.2) is **not** accepted: the
  server answers ``HTTP/1.1 200`` instead of ``101 Switching Protocols``.
  That is a known gap (``flare.http.alpn_dispatch.dispatch_h2c_upgrade``
  exists but the server loop never calls it), so it is asserted as the
  current behaviour — if flare ever wires it up, this test is the tripwire
  that says the docs must be updated too.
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


def case_upgrade_not_accepted() -> None:
    """``Upgrade: h2c`` is answered as HTTP/1.1 — the documented gap."""
    print("--- Upgrade: h2c is not accepted (known gap) ---")
    empty_settings = b"\x00\x00\x00\x04\x00\x00\x00\x00\x00"
    payload = base64.urlsafe_b64encode(empty_settings).decode().rstrip("=")
    req = (
        "GET / HTTP/1.1\r\n"
        f"Host: {HOST}:{PORT}\r\n"
        "Connection: Upgrade, HTTP2-Settings\r\n"
        "Upgrade: h2c\r\n"
        f"HTTP2-Settings: {payload}\r\n"
        "\r\n"
    )
    sock = socket.create_connection((HOST, PORT), timeout=5.0)
    sock.sendall(req.encode())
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
    sock.close()
    status_line = head.split(b"\r\n")[0].decode(errors="replace")
    check(
        "no 101 Switching Protocols",
        "101" not in status_line,
        f"status line={status_line!r} — flare now accepts the h2c upgrade,"
        " so docs/http3.md and README gap #6 must be updated",
    )
    check(
        "answered as HTTP/1.1 instead",
        status_line.startswith("HTTP/1.1 200"),
        f"status line={status_line!r}",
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
    case_upgrade_not_accepted()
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
