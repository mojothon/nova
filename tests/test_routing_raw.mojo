"""Regression net for the raw routing lane and admission gates.

``routing.raw`` (the exact-match ``METHOD /path`` lane that serves
health probes and SSE endpoints on the reactor thread) and
``core.backpressure``'s ``ConcurrencyGate`` (the per-route admission
counter behind ``max_concurrent``) had no direct tests — every consumer
only exercised them through a mounted app.

Covered here, all offline:

* ``_raw_key`` — the query string is stripped from the path half, at
  the first ``?`` only;
* ``RawRouter.add`` / ``lookup`` — exact match, per-method keys, the
  lookup path strips a query string so ``GET /health?verbose=1`` hits
  the ``GET /health`` route; method matching is case-sensitive by
  contract (the docstring demands uppercase, flare's parser hands us
  uppercase on the wire);
* ``methods_for`` — collects every method on a path (for the ``Allow``
  header of a 405), strips the query string, returns an empty list for
  unknown paths;
* ``count`` / ``has_offload`` — the offload flag flips only when at
  least one route asks for the worker pool;
* ``ConcurrencyGate`` — disabled gates (limit <= 0) admit everything
  and keep ``in_flight`` at 0; enabled gates admit up to the limit,
  refuse (and undo) beyond it, recover after release, and copies share
  one counter (the pointer is copied, not the cell).
"""

from std.collections import Optional

from flare.http import Request, Response

from nova.core.backpressure import ConcurrencyGate
from nova.http import text
from nova.routing.raw import RawRouteHandler, RawRouter, _raw_key
from nova.testing.check import check


def _ok(req: Request) raises -> Response:
    return text("ok")


def _ok2(req: Request) raises -> Response:
    return text("ok2")


# ── key building ──────────────────────────────────────────────────


def case_raw_key_strips_query() raises:
    check(
        _raw_key("GET", "/health?verbose=1") == "GET /health",
        "query string stripped from the key",
    )
    check(
        _raw_key("GET", "/x?a=b?c") == "GET /x",
        "strips at the first question mark only",
    )
    check(_raw_key("POST", "/x") == "POST /x", "no query, no strip")
    # a leading "?" sits at position 0 — the >= bound must still
    # strip (to an empty path), a > bound would keep the whole url

    check(_raw_key("GET", "?a=1") == "GET ", "a leading ? strips to empty")


def case_methods_for_leading_question_mark() raises:
    """A route registered with a leading-? path IS the empty path.

    Both ``add`` and ``methods_for`` strip the query — at position 0
    that strip yields the empty string on BOTH sides, so "?x" and ""
    are the same key. A > bound in methods_for (strip skipped at
    position 0) would keep the requested url as "?x", which no longer
    matches the empty path half, and the route would go invisible in
    the Allow probe.
    """
    var r = RawRouter()
    r.add("GET", "?x", _ok)
    check(_raw_key("GET", "?x") == "GET ", "the key IS the empty path")
    var out = r.methods_for("?x")
    check(
        out.__len__() == 1 and String(out[0]) == "GET",
        "the leading-? route is reachable as the empty path",
    )


# ── lookup semantics ──────────────────────────────────────────────


def _found(opt: Optional[RawRouteHandler]) raises -> Bool:
    var ok = False
    if opt:
        ok = True
    return ok


def case_lookup_exact_and_per_method() raises:
    var r = RawRouter()
    r.add("GET", "/health", _ok)
    r.add("POST", "/health", _ok2)

    check(_found(r.lookup("GET", "/health")), "registered route is found")
    check(
        not _found(r.lookup("PATCH", "/health")),
        "unregistered method misses",
    )
    check(
        _found(r.lookup("GET", "/health?verbose=1")),
        "lookup strips the query string",
    )
    check(
        not _found(r.lookup("GET", "/health/")),
        "trailing slash is a different route (exact match)",
    )


def case_lookup_case_sensitive_by_contract() raises:
    # Locked behaviour: registration and lookup must agree in case.
    # flare hands uppercase methods on the wire and the docstring
    # demands uppercase at registration, so a lowercase registration
    # simply never matches — recorded here so a future normalisation
    # is a deliberate change, not an accident.
    var r = RawRouter()
    r.add("GET", "/a", _ok)
    check(not _found(r.lookup("get", "/a")), "lowercase method does not match")
    check(_found(r.lookup("GET", "/a")), "uppercase matches")


def case_methods_for_allow_header() raises:
    var r = RawRouter()
    r.add("GET", "/multi", _ok)
    r.add("POST", "/multi", _ok2)
    r.add("DELETE", "/other", _ok)

    var ms = r.methods_for("/multi")
    check(len(ms) == 2, "both methods collected, got " + String(len(ms)))
    var found_get = False
    var found_post = False
    for i in range(len(ms)):
        if ms[i] == "GET":
            found_get = True
        if ms[i] == "POST":
            found_post = True
    check(found_get and found_post, "GET and POST both present")

    check(len(r.methods_for("/multi?x=1")) == 2, "query string stripped")
    check(len(r.methods_for("/never")) == 0, "unknown path is empty")
    check(len(r.methods_for("/")) == 0, "root is empty here")


def case_count_and_offload_flag() raises:
    var r = RawRouter()
    check(r.count() == 0, "empty router counts 0")
    check(not r.has_offload(), "no routes, no offload")
    r.add("GET", "/sync", _ok, offload=False)
    check(r.count() == 1, "one route registered")
    check(not r.has_offload(), "offload=False does not flip the flag")
    r.add("GET", "/async", _ok, offload=True)
    check(r.has_offload(), "one offloaded route flips the flag")


# ── ConcurrencyGate ───────────────────────────────────────────────


def case_gate_disabled_admits_all() raises:
    var g = ConcurrencyGate(0)
    check(not g.enabled(), "limit 0 disables the gate")
    for _ in range(100):
        check(g.try_acquire(), "disabled gate always admits")
    check(g.in_flight() == 0, "disabled gate never counts")
    g.release()
    check(g.in_flight() == 0, "release on a disabled gate is a no-op")

    var g2 = ConcurrencyGate(-5)
    check(not g2.enabled(), "negative limit also disables")


def case_gate_limits_and_recovers() raises:
    var g = ConcurrencyGate(2)
    check(g.enabled(), "limit 2 enables the gate")
    check(g.try_acquire(), "first admits")
    check(g.try_acquire(), "second admits")
    check(g.in_flight() == 2, "two in flight")
    check(not g.try_acquire(), "third is refused")
    check(g.in_flight() == 2, "refusal undoes its own increment")
    g.release()
    check(g.in_flight() == 1, "release gives a slot back")
    check(g.try_acquire(), "slot is available again")
    g.release()
    g.release()
    check(g.in_flight() == 0, "drains to zero")


def case_gate_copies_share_counter() raises:
    var g = ConcurrencyGate(3)
    _ = g.try_acquire()
    var h = g  # copies share the heap cell
    check(h.in_flight() == 1, "the copy sees the same count")
    _ = h.try_acquire()
    check(g.in_flight() == 2, "original sees the copy's acquisition")
    h.release()
    check(g.in_flight() == 1, "original sees the copy's release")


def main() raises:
    print()
    print("=== raw routing + admission gate regression net ===")
    print()

    case_raw_key_strips_query()
    case_methods_for_leading_question_mark()
    case_lookup_exact_and_per_method()
    case_lookup_case_sensitive_by_contract()
    case_methods_for_allow_header()
    case_count_and_offload_flag()
    case_gate_disabled_admits_all()
    case_gate_limits_and_recovers()
    case_gate_copies_share_counter()

    print()
    print("all raw routing cases passed")
