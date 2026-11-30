"""Tests for request body size limit (max_body_size).

Covers:
    - Default (no limit) — large bodies pass through
    - Limit set — small bodies pass, large bodies → 413
    - Exact boundary (body == limit) passes
    - Middleware still runs for 413 responses
"""

from std.python import Python, PythonObject
from std.collections import Optional, List

from nova.http import Request, Response, HeaderMap, text
from nova.app import Nova
from nova.core.request import NovaRequest
from nova.testing.client import TestClient, body_text


# ── Handlers ────────────────────────────────────────────────────────


def _ok(req: NovaRequest) raises -> Response:
    return Response(status=200, reason="OK")


def _echo_len(req: NovaRequest) raises -> Response:
    var resp = Response(status=200, reason="OK")
    var size_str = String(len(req.body))
    # Add body length as a custom header for verification
    _ = resp.headers.set("X-Body-Len", size_str)
    return resp^


# ── Helpers ──────────────────────────────────────────────────────────


def _body_of_size(n: Int) raises -> List[UInt8]:
    """Build a byte list of size *n* filled with 'x'."""
    var b = List[UInt8](length=n, fill=UInt8(ord("x")))
    return b^


def _assert_status(resp: Response, expected: Int, msg: String) raises:
    if resp.status != expected:
        raise Error("FAIL: " + msg + " — expected " + String(expected) + " got " + String(resp.status))


def _assert_true(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


# ── Tests ────────────────────────────────────────────────────────────


def test_default_limit_passes_small() raises:
    """Default 10 MiB limit: bodies under it pass through."""
    var app = Nova()
    app.post("/echo", _echo_len)
    var client = TestClient.from_app(app)

    var big_body = _body_of_size(1024 * 1024)  # 1 MB < 10 MiB default
    var resp = client.post("/echo", body=big_body^)
    _assert_status(resp, 200, "1MB body passes under default 10MiB limit")
    print("[PASS] default_limit_passes_small")


def test_default_limit_rejects_oversize() raises:
    """Default 10 MiB limit: bodies over it return 413."""
    var app = Nova()
    app.post("/echo", _echo_len)
    var client = TestClient.from_app(app)

    var huge_body = _body_of_size(10 * 1024 * 1024 + 1)  # 10 MiB + 1 B
    var resp = client.post("/echo", body=huge_body^)
    _assert_status(resp, 413, "10MiB+1 body exceeds default limit → 413")
    _assert_true(
        body_text(resp).find("Request body too large") != -1,
        "the 413 body names the limit: " + body_text(resp),
    )
    print("[PASS] default_limit_rejects_oversize")


def test_disable_limit_negative() raises:
    """Disabling the limit with set_max_body_size(-1) restores the
    unlimited behavior."""
    var app = Nova()
    app.set_max_body_size(-1)
    app.post("/echo", _echo_len)
    var client = TestClient.from_app(app)

    var big_body = _body_of_size(12 * 1024 * 1024)  # > default cap
    var resp = client.post("/echo", body=big_body^)
    _assert_status(resp, 200, "12MB body passes after disabling limit")
    print("[PASS] disable_limit_negative")


def test_body_within_limit() raises:
    """Body smaller than limit passes through."""
    var app = Nova()
    app.set_max_body_size(1000)
    app.post("/echo", _echo_len)
    var client = TestClient.from_app(app)

    var small_body = _body_of_size(500)
    var resp = client.post("/echo", body=small_body^)
    _assert_status(resp, 200, "500-byte body within 1000-byte limit")
    print("[PASS] body_within_limit")


def test_body_at_exact_limit() raises:
    """Body exactly at limit passes through."""
    var app = Nova()
    app.set_max_body_size(100)
    app.post("/echo", _echo_len)
    var client = TestClient.from_app(app)

    var exact_body = _body_of_size(100)
    var resp = client.post("/echo", body=exact_body^)
    _assert_status(resp, 200, "body at exact limit passes")
    print("[PASS] body_at_exact_limit")


def test_body_exceeds_limit() raises:
    """Body exceeding limit returns 413."""
    var app = Nova()
    app.set_max_body_size(100)
    app.post("/echo", _echo_len)
    var client = TestClient.from_app(app)

    var large_body = _body_of_size(101)
    var resp = client.post("/echo", body=large_body^)
    _assert_status(resp, 413, "101-byte body exceeds 100-byte limit → 413")
    print("[PASS] body_exceeds_limit")


def test_get_no_body_never_limited() raises:
    """GET requests with no body are never limited."""
    var app = Nova()
    app.set_max_body_size(10)  # very small limit
    app.get("/hi", _ok)
    var client = TestClient.from_app(app)

    var resp = client.get("/hi")
    _assert_status(resp, 200, "GET with empty body passes small limit")
    print("[PASS] get_no_body_never_limited")


def test_large_body_significantly_over_limit() raises:
    """A body 100x over limit still gets 413."""
    var app = Nova()
    app.set_max_body_size(1024)  # 1 KB
    app.post("/echo", _echo_len)
    var client = TestClient.from_app(app)

    var huge_body = _body_of_size(100 * 1024)  # 100 KB
    var resp = client.post("/echo", body=huge_body^)
    _assert_status(resp, 413, "100KB body over 1KB limit → 413")
    print("[PASS] large_body_significantly_over_limit")


def test_limit_zero_blocks_all() raises:
    """Zero max_body_size blocks all requests with any body."""
    var app = Nova()
    app.set_max_body_size(0)
    app.post("/echo", _echo_len)
    var client = TestClient.from_app(app)

    var tiny_body = _body_of_size(1)
    var resp = client.post("/echo", body=tiny_body^)
    _assert_status(resp, 413, "1-byte body with limit=0 → 413")
    print("[PASS] limit_zero_blocks_all")


# ── Runner ───────────────────────────────────────────────────────────


def _raw_echo(req: Request) raises -> Response:
    """Raw-lane handler: sees the Flare Request, no NovaRequest."""
    return text(String(len(req.body)))


def test_raw_lane_honours_the_limit() raises:
    """The raw lane runs its OWN body-limit guard._serve_raw
    bypasses the middleware chain, so the guard there is the only
    one a raw POST ever meets — and it must be `len(body) >
    limit` (exact limit passes), not `>=`.
    """
    var app = Nova()
    app.set_max_body_size(100)
    app.raw_post("/raw", _raw_echo)
    var client = TestClient.from_app(app)

    var exact_body = _body_of_size(100)
    var resp = client.post("/raw", body=exact_body^)
    _assert_status(resp, 200, "raw body at exact limit passes")

    var large_body = _body_of_size(101)
    var bad = client.post("/raw", body=large_body^)
    _assert_status(bad, 413, "raw body over the limit gets 413")
    print("[PASS] raw_lane_honours_the_limit")

def main() raises:
    test_default_limit_passes_small()
    test_default_limit_rejects_oversize()
    test_disable_limit_negative()
    test_body_within_limit()
    test_body_at_exact_limit()
    test_body_exceeds_limit()
    test_get_no_body_never_limited()
    test_large_body_significantly_over_limit()
    test_limit_zero_blocks_all()
    test_raw_lane_honours_the_limit()
    print("\n=== Body Size Limit: ALL TESTS PASSED ===")
