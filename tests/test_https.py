#!/usr/bin/env python3
"""Nova HTTPS/TLS integration tests (PLAN.md #14).

Prerequisites:
    /tmp/nova_https_test must be running on 127.0.0.1:8443 with a
    self-signed cert at /tmp/nova_tls_cert.pem + /tmp/nova_tls_key.pem
    (started by tests/run_tests.sh section 53).

Usage:
    python3 tests/test_https.py

Exit codes:
    0 — all tests passed
    1 — one or more tests failed
"""

import http.client
import ssl
import sys

HOST = "127.0.0.1"
PORT = 8443

OK = 0
FAIL = 0

# Self-signed cert: skip client-side verification (test-only).
CTX = ssl._create_unverified_context()


def new_conn(timeout: float = 10) -> http.client.HTTPSConnection:
    return http.client.HTTPSConnection(HOST, PORT, context=CTX, timeout=timeout)


def check(name: str, cond: bool, detail: str = "") -> None:
    global OK, FAIL
    if cond:
        OK += 1
        print(f"  PASS  {name}")
    else:
        FAIL += 1
        print(f"  FAIL  {name}  {detail}")


def main() -> int:
    # ── 1. Plain GET over TLS ─────────────────────────────────────────────
    print("--- HTTPS basic GET ---")
    c = new_conn()
    c.request("GET", "/")
    r = c.getresponse()
    body = r.read().decode()
    check("GET / status 200", r.status == 200, f"status={r.status}")
    check("GET / body", body == "Hello, Nova!", f"body={body!r}")
    check("GET / HTTP/1.1", r.version == 11, f"version={r.version}")
    c.close()

    # ── 2. JSON route ─────────────────────────────────────────────────────
    print("--- HTTPS JSON route ---")
    c = new_conn()
    c.request("GET", "/root")
    r = c.getresponse()
    body = r.read().decode()
    check("GET /root status 200", r.status == 200, f"status={r.status}")
    check(
        "GET /root JSON body",
        '"message": "Hello from Nova Framework!"' in body and '"status": "success"' in body,
        f"body={body!r}",
    )
    c.close()

    # ── 3. POST with body ─────────────────────────────────────────────────
    print("--- HTTPS POST ---")
    c = new_conn()
    payload = '{"hello": "world"}'
    c.request("POST", "/echo", body=payload, headers={"Content-Type": "application/json"})
    r = c.getresponse()
    body = r.read().decode()
    check("POST /echo status 200", r.status == 200, f"status={r.status}")
    check(
        "POST /echo reflects body",
        '"echo": "pong"' in body and '"length": 18' in body,
        f"body={body!r}",
    )
    c.close()

    # ── 4. Unknown route → 404 ────────────────────────────────────────────
    print("--- HTTPS 404 ---")
    c = new_conn()
    c.request("GET", "/definitely/not/here")
    r = c.getresponse()
    _ = r.read()
    check("GET unknown status 404", r.status == 404, f"status={r.status}")
    c.close()

    # ── 5. Keep-alive: two requests on one connection ────────────────────
    print("--- HTTPS keep-alive ---")
    c = new_conn()
    c.request("GET", "/")
    r1 = c.getresponse()
    b1 = r1.read().decode()
    c.request("GET", "/root")
    r2 = c.getresponse()
    b2 = r2.read().decode()
    check(
        "two requests, one connection",
        r1.status == 200 and r2.status == 200 and b1 == "Hello, Nova!",
        f"r1={r1.status} r2={r2.status} b1={b1!r}",
    )
    c.close()

    # ── 6. Connection: close tears the connection down ───────────────────
    # Raw TLS socket: after the response the server must close, so recv
    # returns EOF. A keep-alive server would hang until the 5 s timeout.
    # (http.client transparently reconnects, so it can't be used here.)
    print("--- HTTPS Connection: close ---")
    import socket

    raw = socket.create_connection((HOST, PORT), timeout=5)
    tls = CTX.wrap_socket(raw, server_hostname=HOST)
    tls.sendall(b"GET / HTTP/1.1\r\nHost: " + HOST.encode() + b"\r\nConnection: close\r\n\r\n")
    data = b""
    eof = False
    try:
        while True:
            chunk = tls.recv(4096)
            if not chunk:
                eof = True
                break
            data += chunk
    except OSError:
        pass
    tls.close()
    check("server honors Connection: close (EOF)", eof, "server kept connection open")
    check("close response is HTTP/1.1 200", b"HTTP/1.1 200" in data, f"data={data[:64]!r}")

    # ── 7. Plain HTTP bytes against the TLS port must fail ───────────────
    print("--- plain HTTP rejected on TLS port ---")
    import socket

    s = socket.create_connection((HOST, PORT), timeout=5)
    s.sendall(b"GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    try:
        s.settimeout(5)
        data = s.recv(256)
        check(
            "plain HTTP gets no valid HTTP response",
            len(data) == 0 or not data.startswith(b"HTTP/1.1"),
            f"got {data[:32]!r}",
        )
    except OSError:
        check("plain HTTP connection dropped", True)
    finally:
        s.close()

    # ── Summary ───────────────────────────────────────────────────────────
    print(f"\nHTTPS results: {OK} passed, {FAIL} failed")
    return 0 if FAIL == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
