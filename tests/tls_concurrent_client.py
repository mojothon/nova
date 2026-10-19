"""TLS client helpers for tests/test_tls_concurrent.mojo (section 113).

Kept on the Python side because the test needs three things stdlib
sockets give us for free: an unverified TLS context, one connection that
sends a request and then deliberately does not read, and a second one
whose latency we time.

These run on the test's **main** thread only. The whole point of the
concurrent dispatch under test is that a Mojo pthread cannot reach
Python — so helpers must never be called from a connection thread.
"""

import socket
import ssl


def open_tls(port, timeout=5.0):
    """One connected TLS socket to 127.0.0.1:port (cert not verified)."""
    ctx = ssl._create_unverified_context()
    raw = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    return ctx.wrap_socket(raw, server_hostname="127.0.0.1")


def wait_eof(sock, timeout=10.0):
    """Block until the peer closes; True on EOF, False on timeout."""
    sock.settimeout(timeout)
    try:
        return sock.recv(1) == b""
    except socket.timeout:
        return False


def send_and_hang(sock, path):
    """Send a request and never read — a peer that occupies its server."""
    sock.sendall(("GET %s HTTP/1.1\r\nHost: t\r\n\r\n" % path).encode())


def open_silent(port, timeout=5.0):
    """Open TCP but never send ClientHello."""
    return socket.create_connection(("127.0.0.1", port), timeout=timeout)


def request(sock, path):
    """Send a request, read whatever comes back, close. Returns str."""
    sock.sendall(
        ("GET %s HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n" % path).encode()
    )
    out = b""
    sock.settimeout(20.0)
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            break
        out += chunk
    try:
        sock.close()
    except OSError:
        pass
    return out.decode("utf-8", "replace")
