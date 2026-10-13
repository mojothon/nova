"""Trusted-proxy / X-Forwarded-For client-IP resolution tests.

Covers:
    - Default (no trusted proxies): X-Forwarded-For is IGNORED — the
      peer address wins, so a spoofed header cannot fake the client.
    - Single trusted hop: XFF value is used when the peer is trusted.
    - Proxy chains: right-to-left walk returns the first untrusted hop.
    - All hops trusted: leftmost (original client) wins.
    - No XFF header with a trusted peer: falls back to the peer.
    - peer_ip() exposes the kernel-observed address.
"""

from std.collections import List

from nova.http import Response, HeaderMap
from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http.responses import text
from nova.testing.client import TestClient, body_text


# ── Handlers ────────────────────────────────────────────────────────


def _ip_echo(req: NovaRequest) raises -> Response:
    return text(req.client_ip())


def _peer_echo(req: NovaRequest) raises -> Response:
    return text(req.peer_ip())


# ── Helpers ─────────────────────────────────────────────────────────


def _query(mut app: Nova, xff: String = "", peer: Bool = False) raises -> String:
    """Send GET /ip through TestClient with an optional XFF header.

    TestClient fixes the peer to ``127.0.0.1`` (see testing/client.mojo),
    which is exactly what we want: the trusted list can key off it.
    """
    var client = TestClient.from_app(app)
    var headers = HeaderMap()
    if xff != "":
        _ = headers.set("X-Forwarded-For", xff)
    var resp = client.get("/ip", headers=headers^)
    if resp.status != 200:
        raise Error("FAIL: expected 200, got " + String(resp.status))
    return body_text(resp)


def _assert_eq(got: String, want: String, msg: String) raises:
    if got != want:
        raise Error("FAIL: " + msg + " — expected '" + want + "', got '" + got + "'")


# ── Tests ────────────────────────────────────────────────────────────


def test_default_ignores_xff() raises:
    """No trusted proxies: spoofed X-Forwarded-For is ignored."""
    var app = Nova()
    app.get("/ip", _ip_echo)
    var ip = _query(app, xff="1.2.3.4")
    _assert_eq(ip, "127.0.0.1", "spoofed XFF ignored without trusted proxies")
    print("[PASS] default_ignores_xff")


def test_trusted_single_hop() raises:
    """Trusted peer + single XFF hop → the XFF value wins."""
    var app = Nova()
    app.set_trusted_proxies(List[String](["127.0.0.1"]))
    app.get("/ip", _ip_echo)
    var ip = _query(app, xff="1.2.3.4")
    _assert_eq(ip, "1.2.3.4", "single trusted hop resolves XFF")
    print("[PASS] trusted_single_hop")


def test_trusted_chain() raises:
    """Proxy chain: right-to-left walk lands on the first untrusted hop."""
    var app = Nova()
    app.set_trusted_proxies(List[String](["127.0.0.1", "10.0.0.1"]))
    app.get("/ip", _ip_echo)
    var ip = _query(app, xff="1.2.3.4, 10.0.0.1")
    _assert_eq(ip, "1.2.3.4", "chain resolves to original client")
    print("[PASS] trusted_chain")


def test_untrusted_last_hop() raises:
    """Nearest hop not in the trusted list is treated as the client."""
    var app = Nova()
    app.set_trusted_proxies(List[String](["127.0.0.1"]))
    app.get("/ip", _ip_echo)
    var ip = _query(app, xff="1.2.3.4, 10.0.0.1")
    _assert_eq(ip, "10.0.0.1", "untrusted nearest hop wins (conservative)")
    print("[PASS] untrusted_last_hop")


def test_all_trusted_returns_leftmost() raises:
    """Every hop trusted → leftmost entry (original client) wins."""
    var app = Nova()
    app.set_trusted_proxies(List[String](["127.0.0.1", "1.2.3.4"]))
    app.get("/ip", _ip_echo)
    var ip = _query(app, xff="1.2.3.4, 127.0.0.1")
    _assert_eq(ip, "1.2.3.4", "all hops trusted → leftmost client")
    print("[PASS] all_trusted_returns_leftmost")


def test_trusted_no_xff_falls_back_to_peer() raises:
    """Trusted peer without XFF header → peer address."""
    var app = Nova()
    app.set_trusted_proxies(List[String](["127.0.0.1"]))
    app.get("/ip", _ip_echo)
    var ip = _query(app)
    _assert_eq(ip, "127.0.0.1", "no XFF falls back to peer")
    print("[PASS] trusted_no_xff_falls_back_to_peer")


def test_peer_ip_is_kernel_addr() raises:
    """The peer_ip() method exposes the kernel-observed address."""
    var app = Nova()
    app.set_trusted_proxies(List[String](["127.0.0.1"]))
    app.get("/ip", _peer_echo)
    var ip = _query(app, xff="1.2.3.4")
    _assert_eq(ip, "127.0.0.1", "peer_ip ignores proxy headers")
    print("[PASS] peer_ip_is_kernel_addr")


def test_untrusted_peer_cannot_forge_xff() raises:
    """A direct client that is not itself a trusted proxy cannot forge XFF.

    A non-empty trusted-proxy list is *not* permission to believe the
    header: the TCP peer must be in the list first.  Otherwise any client
    that can reach the server directly picks an arbitrary address, and
    every rate limit, audit line and address-based rule keyed off
    ``client_ip()`` sees the forged one.
    """
    var app = Nova()
    app.set_trusted_proxies(List[String](["10.0.0.1"]))
    app.get("/ip", _ip_echo)
    var ip = _query(app, xff="1.2.3.4")
    _assert_eq(ip, "127.0.0.1", "untrusted peer falls back to kernel address")
    print("[PASS] untrusted_peer_cannot_forge_xff")


# ── Runner ───────────────────────────────────────────────────────────


def main() raises:
    test_default_ignores_xff()
    test_trusted_single_hop()
    test_trusted_chain()
    test_untrusted_last_hop()
    test_all_trusted_returns_leftmost()
    test_trusted_no_xff_falls_back_to_peer()
    test_peer_ip_is_kernel_addr()
    test_untrusted_peer_cannot_forge_xff()
    print("\n=== Trusted Proxy: ALL TESTS PASSED ===")
