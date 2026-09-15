"""Backpressure: per-route concurrency gates.

A reactor serves its connections one at a time, so a slow endpoint
occupies it for the whole handler and every other request queues
behind it.  A gate caps how many requests of one route may be in
flight; the surplus is rejected with 503 instead of queueing.

Two things are under test here:

* The gate primitive itself — acquire/release/overflow.
* The wiring into the pipeline — a capped route still answers
  normally, and a handler that raises does **not** leak its slot (the
  classic semaphore bug: one 500 permanently shrinks the route).

Rejection under real concurrency lives in ``test_offload_lane.mojo``:
on a single-threaded reactor requests never overlap, so only parked
handlers can trip a gate.
"""

from nova.app import Nova
from nova.core.backpressure import ConcurrencyGate
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text
from nova.testing import TestClient, body_text
from nova.testing.check import check


def ok(req: NovaRequest) raises -> Response:
    """Always answers 200."""
    return text("ok")


def boom(req: NovaRequest) raises -> Response:
    """Always fails — used to prove the gate is released on error."""
    raise Error("boom")


def main() raises:
    test_gate_admits_up_to_limit()
    test_gate_disabled_when_limit_zero()
    test_capped_route_still_serves()
    test_error_releases_the_gate()
    print("test_backpressure: 4 passed")


def test_gate_admits_up_to_limit() raises:
    """A limit-2 gate admits two, rejects the third, reopens on release."""
    var gate = ConcurrencyGate(2)
    check(gate.enabled(), "a positive limit should enable the gate")
    check(gate.try_acquire(), "first slot should be free")
    check(gate.try_acquire(), "second slot should be free")
    check(not gate.try_acquire(), "third acquire should be rejected")
    check(gate.in_flight() == 2, "in_flight should stay at the limit")
    gate.release()
    check(gate.try_acquire(), "slot should reopen after release")


def test_gate_disabled_when_limit_zero() raises:
    """The default gate is a no-op, so uncapped routes allocate nothing."""
    var gate = ConcurrencyGate(0)
    check(not gate.enabled(), "limit 0 should disable the gate")
    for _ in range(100):
        check(gate.try_acquire(), "a disabled gate never rejects")
    check(gate.in_flight() == 0, "a disabled gate counts nothing")


def test_capped_route_still_serves() raises:
    """Adding a cap must not change the happy path."""
    var app = Nova()
    app.get("/ok", ok, max_concurrent=8)
    var c = TestClient.from_app(app)
    var resp = c.get("/ok")
    check(resp.status == 200, "capped route should answer 200")
    check(body_text(resp) == "ok", "capped route body should be 'ok'")


def test_error_releases_the_gate() raises:
    """A failing handler must give its slot back.

    TestClient is sequential, so this cannot trip the gate — it checks
    the opposite failure: a slot leaked by an exception would turn the
    second request into a 503, because the gate would refuse it before
    the handler ever runs.
    """
    var app = Nova()
    app.get("/boom", boom, max_concurrent=1)
    var c = TestClient.from_app(app)

    var first = c.get("/boom")
    check(first.status == 500, "first request should surface the error")

    var second = c.get("/boom")
    check(
        second.status != 503,
        "gate leaked a slot: the second request was shed instead of"
        " reaching the handler",
    )
    check(second.status == 500, "second request should surface the error")
