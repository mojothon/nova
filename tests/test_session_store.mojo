"""Regression net for the session store internals — ``session.store``.

``test_session.mojo`` drives the middleware end to end (cookie round
trips, rotation), but the store's own contracts were never asserted:
payload encoding round trips, the non-string-value compatibility
spelling, ``ttl_sec=0`` expiry, lazy deletion, the sweep's return
value, and the redis address parser.

Covered here (memory backend fully offline; the two Redis cases need a
live server on ``NOVA_REDIS_PORT`` (default 6399), started by
``tests/run_tests.sh`` section 46a):

* ``_encode_data`` / ``_decode_data`` round trip — empty dict, empty
  values, multi-byte values (Chinese + emoji), quotes and backslashes
  (JSON escaping), multiple keys;
* ``_decode_object`` compatibility rule — values that are not strings
  (payloads written before sessions became all-text) keep their JSON
  spelling instead of being dropped;
* ``_to_int`` — digits only: leading zeros parse, an empty string and
  non-digits raise (never a silent ``0``);
* ``_parse_addr`` — ``host:port`` split, an address without a colon or
  with a leading colon raises, a non-numeric port raises;
* ``SessionMemory`` TTL semantics — ``ttl_sec=0`` expires immediately
  (monotonic deadline `now >= deadline`), ``get`` on an expired sid
  lazily deletes it and returns an empty dict, ``count`` still holds
  the entry until something sweeps it;
* ``sweep`` — drops exactly the expired entries, keeps the live ones,
  returns the number it dropped;
* ``delete`` — pops both tables, tolerates absent sids.
"""

from std.python import Python
from std.collections import Dict

from std.memory import Pointer
from std.memory.alloc import unsafe_alloc

from nova.session.store import (
    RedisSessionStore,
    SessionMemory,
    _decode_data,
    _decode_object,
    _encode_data,
    _parse_addr,
    _store_delete,
    _store_get,
    _store_set,
    _to_int,
    session_memory_of,
)
from nova.testing.check import check


def _redis_port() raises -> Int:
    var getenv = Python.evaluate("lambda k, d: __import__('os').environ.get(k, d)")
    return Int(py=getenv("NOVA_REDIS_PORT", "6399"))


# ── payload encoding ──────────────────────────────────────────────


def case_encode_decode_roundtrip() raises:
    var empty = Dict[String, String]()
    check(_decode_data(_encode_data(empty)).__len__() == 0, "empty dict round trips")

    var one = Dict[String, String]()
    one["user"] = "alice"
    var back = _decode_data(_encode_data(one))
    check(back.__len__() == 1, "one key round trips")
    check(back["user"] == "alice", "value survives verbatim")

    var tricky = Dict[String, String]()
    tricky["quote"] = "say \"hi\""
    tricky["backslash"] = "C:\\path\\to"
    tricky["newline"] = "line1\nline2"
    tricky["unicode"] = "你好 🌏"
    var tback = _decode_data(_encode_data(tricky))
    check(tback.__len__() == 4, "all four tricky keys round trip")
    check(tback["quote"] == "say \"hi\"", "quotes survive the JSON escape")
    check(tback["backslash"] == "C:\\path\\to", "backslashes survive")
    check(tback["newline"] == "line1\nline2", "newlines survive")
    check(tback["unicode"] == "你好 🌏", "multi-byte values survive")


def case_decode_keeps_nonstring_json_spelling() raises:
    # Payloads written before sessions became all-text: a number, a
    # bool, null and an array keep their JSON spelling instead of
    # being dropped.
    var obj = _decode_data('{"n":42,"b":true,"x":null,"arr":[1,2]}')
    check(obj.__len__() == 4, "all four non-string values kept")
    check(obj["n"] == "42", "number keeps JSON spelling")
    check(obj["b"] == "true", "bool keeps JSON spelling")
    check(obj["x"] == "null", "null keeps JSON spelling")
    check(obj["arr"] == "[1,2]", "array keeps compact JSON spelling")


def case_decode_bad_json_raises() raises:
    var raised = False
    try:
        var _ = _decode_data("not json at all")
    except e:
        raised = True
    check(raised, "a corrupt payload raises instead of yielding garbage")


# ── _to_int ───────────────────────────────────────────────────────


def case_to_int() raises:
    check(_to_int("6379") == 6379, "plain digits parse")
    check(_to_int("007") == 7, "leading zeros parse")
    check(_to_int("0") == 0, "zero parses")

    var raised_empty = False
    var empty_msg = ""
    try:
        var _ = _to_int("")
    except e:
        raised_empty = True
        empty_msg = String(e)
    check(raised_empty, "empty string raises")
    check(
        empty_msg.startswith("session: expected a number"),
        "empty message names the parse: " + empty_msg,
    )

    var raised_text = False
    var text_msg = ""
    try:
        var _ = _to_int("6a79")
    except e:
        raised_text = True
        text_msg = String(e)
    check(raised_text, "non-digit raises, never a silent 0")
    check(
        text_msg.startswith("session: ")
        and text_msg.find("' is not a number") >= 0,
        "non-digit message quotes the input: " + text_msg,
    )


# ── _parse_addr ───────────────────────────────────────────────────


def case_parse_addr() raises:
    var host, port = _parse_addr("127.0.0.1:6379")
    check(host == "127.0.0.1", "host half")
    check(port == 6379, "port half")

    var bad = List[String]()
    bad.append("no-port-here")
    bad.append(":6379")
    for i in range(len(bad)):
        var raised = False
        try:
            var _ = _parse_addr(bad[i])
        except e:
            raised = True
        check(raised, "bad address raises: " + bad[i])

    var raised_port = False
    try:
        var _ = _parse_addr("localhost:abc")
    except e:
        raised_port = True
    check(raised_port, "non-numeric port raises")


# ── SessionMemory TTL semantics ───────────────────────────────────


def case_ttl_zero_expires_immediately() raises:
    var s = SessionMemory()
    var d = Dict[String, String]()
    d["k"] = "v"
    s.set("sid-a", d, 0)
    check(not s.has("sid-a"), "ttl 0 expires immediately")
    check(s.get("sid-a").__len__() == 0, "expired sid reads as empty")
    # has() lazily deletes the expired entry on the way out, so the
    # table is empty again without an explicit sweep.
    check(s.count() == 0, "the lazy delete already removed it")


def case_long_ttl_stays_live() raises:
    var s = SessionMemory()
    var d = Dict[String, String]()
    d["user"] = "bob"
    s.set("sid-live", d, 3600)
    check(s.has("sid-live"), "a fresh session is live")
    var back = s.get("sid-live")
    check(back.__len__() == 1, "data decodes back")
    check(back["user"] == "bob", "value survives the store")
    # Overwrite with new data — the store is last-write-wins.
    var d2 = Dict[String, String]()
    d2["user"] = "carol"
    s.set("sid-live", d2, 3600)
    check(s.get("sid-live")["user"] == "carol", "overwrite wins")


def case_short_ttl_lapses_with_real_time() raises:
    """A one-second TTL actually expires after one second.

    Every other TTL case pins the zero-lapse boundary (ttl 0 is
    already dead, ttl 3600 is alive).  This one lets the monotonic
    clock actually move: a ttl-1 session must be live immediately
    and dead after the second has passed — the multiplier that turns
    ``ttl_sec`` into deadline milliseconds has a time dimension the
    zero cases cannot see.
    """
    var s = SessionMemory()
    var d = Dict[String, String]()
    d["u"] = "v"
    s.set("sid-1s", d, 1)
    check(s.has("sid-1s"), "a one-second session is alive right away")

    var py_sleep = Python.evaluate("lambda: __import__('time').sleep(1.1)")
    _ = py_sleep()
    check(not s.has("sid-1s"), "after the second it is gone")
    check(s.count() == 0, "the lazy delete reclaimed it")


def case_sweep_drops_exactly_expired() raises:
    var s = SessionMemory()
    var dead = Dict[String, String]()
    dead["x"] = "1"
    var live = Dict[String, String]()
    live["y"] = "2"
    s.set("dead-1", dead, 0)
    s.set("dead-2", dead, 0)
    s.set("live-1", live, 3600)
    check(s.count() == 3, "three entries held")

    var dropped = s.sweep()
    check(dropped == 2, "sweep drops exactly the expired, got " + String(dropped))
    check(s.count() == 1, "one live entry remains")
    check(s.has("live-1"), "the live entry survives")
    check(not s.has("dead-1"), "the expired one is gone")
    check(s.sweep() == 0, "a second sweep finds nothing")


def case_delete_pops_both_tables() raises:
    var s = SessionMemory()
    var d = Dict[String, String]()
    d["k"] = "v"
    s.set("sid-x", d, 3600)
    s.delete("sid-x")
    check(not s.has("sid-x"), "deleted sid is gone")
    check(s.count() == 0, "both entries and expiry tables popped")
    s.delete("never-existed")
    check(s.count() == 0, "deleting an absent sid is not an error")


def case_memory_handle_roundtrip_and_missing_cell() raises:
    """The raw handle rebuilds to the same cell; a missing cell is a bug.

    The middleware carries the store as an opaque ``UInt8`` pointer in
    its config: ``raw()`` → ``session_memory_of`` must land on the same
    cell (two mounts must not cross, one mount's middleware and handler
    must agree).  A memory backend configured without a cell is an
    install-path bug, so ``session_memory_of`` raises rather than
    fabricating a fresh private store that silently diverges.  And the
    ``_store_*`` memory dispatch honours absence as ``False``.
    """
    var s = SessionMemory()
    var rebuilt = session_memory_of(s.raw())

    # a configured-without-cell backend raises with its named message
    var cell_raised = False
    var cell_msg = ""
    try:
        var _ = session_memory_of(
            Optional[Pointer[UInt8, MutUntrackedOrigin]]()
        )
    except e:
        cell_raised = True
        cell_msg = String(e)
    check(cell_raised, "a missing store cell raises")
    check(
        cell_msg.startswith("session: no memory store was installed"),
        "missing-cell message names the install path: " + cell_msg,
    )

    var data = Dict[String, String]()
    data["user"] = "alice"
    s.set("sid-h", data, 60)
    check(
        rebuilt.get("sid-h")["user"] == "alice",
        "the rebuilt handle sees the original cell's writes",
    )

    var data2 = Dict[String, String]()
    data2["user"] = "bob"
    rebuilt.set("sid-r", data2, 60)
    check(
        s.get("sid-r")["user"] == "bob",
        "and writes through the rebuild land in the original cell",
    )

    var raised = False
    try:
        var _ = session_memory_of(
            Optional[Pointer[UInt8, MutUntrackedOrigin]]()
        )
    except e:
        raised = True
    check(raised, "a missing cell raises, never a fabricated store")

    var data3 = Dict[String, String]()
    data3["k"] = "v"
    _store_set("memory", "sid-d", data3, 60, "", s.raw())
    var out = Dict[String, String]()
    check(_store_get("memory", "sid-d", "", s.raw(), out), "set→get via dispatch")
    check(out["k"] == "v", "the dispatched data round-trips")
    check(
        not _store_get("memory", "sid-absent", "", s.raw(), out),
        "an absent sid is False, not an empty success",
    )
    _store_delete("memory", "sid-d", "", s.raw())
    check(
        not _store_get("memory", "sid-d", "", s.raw(), out),
        "delete drops it from the dispatched view too",
    )


def case_redis_store_struct_roundtrip() raises:
    """The struct API must share one key prefix with the dispatch layer."""
    var rs = RedisSessionStore("127.0.0.1", _redis_port())
    _ = rs.set("sid-st", '{"d": {"user": "erin"}, "e": 9999999999}', 60)
    var got = rs.get("sid-st")
    check(got is not None, "struct set makes the payload readable")
    _ = rs.delete("sid-st")
    var gone = rs.get("sid-st")
    check(gone is None, "struct delete removes the key")
    rs.close()


def case_redis_backend_roundtrip() raises:
    """The redis backend wraps the payload and honours delete; absent is False.

    ``_store_set`` nests the session dict under ``"d"`` inside a JSON
    envelope — ``_store_get`` must unwrap the same envelope, so the two
    backends cannot drift in payload spelling.  A missing sid is
    ``False`` without an exception, and delete really drops the key.
    """
    var data = Dict[String, String]()
    data["user"] = "carol"
    var addr = "127.0.0.1:" + String(_redis_port())
    _store_set("redis", "sid-x", data, 60, addr, Optional[Pointer[UInt8, MutUntrackedOrigin]]())

    var out = Dict[String, String]()
    check(_store_get("redis", "sid-x", addr, Optional[Pointer[UInt8, MutUntrackedOrigin]](), out),
          "redis set→get")
    check(out["user"] == "carol", "the payload survives the envelope")

    var data2 = Dict[String, String]()
    data2["user"] = "dan"
    _store_set("redis", "sid-x", data2, 60, addr, Optional[Pointer[UInt8, MutUntrackedOrigin]]())
    var out2 = Dict[String, String]()
    check(_store_get("redis", "sid-x", addr, Optional[Pointer[UInt8, MutUntrackedOrigin]](), out2),
          "redis overwrite→get")
    check(out2["user"] == "dan", "the overwrite wins")

    check(
        not _store_get("redis", "sid-absent", addr, Optional[Pointer[UInt8, MutUntrackedOrigin]](), out2),
        "an absent sid is False without raising",
    )

    _store_delete("redis", "sid-x", addr, Optional[Pointer[UInt8, MutUntrackedOrigin]]())
    check(
        not _store_get("redis", "sid-x", addr, Optional[Pointer[UInt8, MutUntrackedOrigin]](), out2),
        "delete drops the key",
    )


def case_sweep_triggers_seen_through_expired_entries() raises:
    """The two automatic sweep triggers had no direct witness.

    ``count()`` is the only window on them: an expired-but-not-yet-
    swept entry still sits in the table, so ``count()`` drops exactly
    when an automatic sweep fires.  The capacity trigger (table grown
    past ``sweep_at``) and the write cadence (every 64 ``set`` calls)
    are amortised-cost machinery — but a mutant that fires them at the
    WRONG time is observable through one expired entry placed as the
    canary: the correct code leaves it in the table, the mutant sweeps
    it away.
    """
    # ── Capacity trigger: the 1.5x headroom is real ────────────────
    # Fill exactly _SWEEP_MAX_PENDING (4096) live entries.  The 4096th
    # write is also the 64th periodic boundary, and that sweep sets
    # sweep_at = live + live/2 = 6144 (correct) — or live = 4096 (the
    # headroom mutant).  The 4097th write (4097 % 64 != 0, so only the
    # capacity trigger can fire) carries the expired canary: with
    # headroom it stays in the table, without it the mutant sweeps it.
    var s = SessionMemory()
    var d = Dict[String, String]()
    d["k"] = "v"
    for i in range(4096):
        s.set("live-" + String(i), d, 3600)
    check(s.count() == 4096, "the fill is clean: 4096 live entries")
    s.set("canary-cap", d, 0)
    check(
        s.count() == 4097,
        "the capacity trigger still has 1.5x headroom: no sweep at 4097",
    )

    # ── Write cadence: 64 means 64, not 32 ─────────────────────────
    # The canary goes in FIRST; at exactly 32 writes a double-counting
    # counter reads 64 and fires the periodic sweep, dropping it.  The
    # correct counter is still mid-cycle, so the canary stays.
    var s2 = SessionMemory()
    s2.set("canary-cad", d, 0)
    for i in range(31):
        s2.set("fill-" + String(i), d, 3600)
    check(
        s2.count() == 32,
        "at 32 writes the periodic sweep has not fired (64 means 64)",
    )
    # And the real boundary: write 64 sweeps it away.
    for i in range(31, 64):
        s2.set("fill-" + String(i), d, 3600)
    check(
        s2.count() == 64,
        "the 64th write fired the periodic sweep and dropped the canary"
        " (64 live fills remain)",
    )
    print("[OK] case_sweep_triggers_seen_through_expired_entries")


def main() raises:
    print()
    print("=== session store regression net ===")
    print()

    case_encode_decode_roundtrip()
    case_decode_keeps_nonstring_json_spelling()
    case_decode_bad_json_raises()
    case_to_int()
    case_parse_addr()
    case_ttl_zero_expires_immediately()
    case_short_ttl_lapses_with_real_time()
    case_long_ttl_stays_live()
    case_sweep_drops_exactly_expired()
    case_sweep_triggers_seen_through_expired_entries()
    case_delete_pops_both_tables()
    case_memory_handle_roundtrip_and_missing_cell()
    case_redis_store_struct_roundtrip()
    case_redis_backend_roundtrip()

    print()
    print("all session store cases passed")
