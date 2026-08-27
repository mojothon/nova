"""HTTP/3 integration test for Nova (PLAN.md P2-2).

Drives the ``h3_server`` binary (``tests/h3_server.mojo``, started by
``tests/run_tests.sh`` section 65) over real QUIC using flare's native
H3 client with REQUIRED TLS verification against the test CA.

Assertions:
1. GET / over H3 → 200, body "Hello, Nova!"          (plain handler)
2. GET /root over H3 → 200, JSON body                (json response)
3. POST /echo over H3 → 200, JSON with echoed length (request body path)
4. GET /missing over H3 → 404                        (router fallthrough)

Also verifies the TCP/TLS side still works on the shared port, proving
both transports serve through the same NovaAppHandler.
"""

from flare.http.client import HttpClient
from flare.tls.config import TlsConfig, TlsVerify


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("Nova H3 test FAILED: " + msg)
    print("  ok:", msg)


def main() raises:
    var tls = TlsConfig(
        verify=TlsVerify.REQUIRED, ca_bundle="/tmp/nova_h3_ca.pem"
    )

    # ── HTTP/3 (QUIC) path ────────────────────────────────────────────
    var h3 = HttpClient(
        tls, "https://127.0.0.1:8443", prefer_http3=True, timeout_ms=10_000
    )

    var r1 = h3.get("/")
    _assert(
        r1.status == 200 and r1.text() == "Hello, Nova!",
        "H3 GET / -> 200 'Hello, Nova!' (got "
        + String(r1.status) + " '" + r1.text() + "')",
    )

    var r2 = h3.get("/root")
    var body2 = r2.text()
    _assert(
        r2.status == 200 and body2.find("Nova Framework") >= 0,
        "H3 GET /root -> 200 JSON with 'Nova Framework' (got "
        + String(r2.status) + " '" + body2 + "')",
    )

    var r3 = h3.post("/echo", "hello-h3")
    var body3 = r3.text()
    _assert(
        r3.status == 200 and body3.find('"length": 8') >= 0,
        "H3 POST /echo -> 200 echoed length 8 (got "
        + String(r3.status) + " '" + body3 + "')",
    )

    var r4 = h3.get("/missing")
    _assert(
        r4.status == 404,
        "H3 GET /missing -> 404 (got " + String(r4.status) + ")",
    )

    # ── TCP/TLS path (same shared handler) ────────────────────────────
    var tcp = HttpClient(
        tls, "https://127.0.0.1:8443", prefer_http3=False, timeout_ms=10_000
    )
    var r5 = tcp.get("/")
    _assert(
        r5.status == 200 and r5.text() == "Hello, Nova!",
        "TCP GET / -> 200 'Hello, Nova!' on shared handler (got "
        + String(r5.status) + " '" + r5.text() + "')",
    )

    print("Nova H3 test PASSED (5 assertions).")
