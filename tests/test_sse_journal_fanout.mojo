"""Integration test for ``nova.http.SseJournalFanOut``.

Requires a running ``redis-server`` (started by ``tests/run_tests.sh``
section 109 on port 6399; override with ``NOVA_REDIS_PORT``).

Two fan-outs over two journal files stand in for two workers, which is
exactly the shape of the gap: each journal is written only by its own
worker, and a client that reconnects onto the other worker used to get a
replay from a journal that never heard this worker's events.

Assertions:
1. a record on worker A lands in worker B's journal after a pump
2. **the point of it**: a client reconnecting onto B replays A's events
3. our own record is not applied twice when the bus echoes it back
4. events without an id are neither recorded nor broadcast
5. order is preserved across workers
6. retention still applies to records that arrived from elsewhere
7. a different topic does not bleed into this journal
8. **nothing arrives without a pump** — delivery is pulled, still
9. a worker that was down stays behind (at-most-once, honestly)
"""

from std.collections import List
from std.os import remove
from std.python import Python, PythonObject

from nova.events import RedisBus
from nova.http.sse import SseChannel, SseEvent, SseJournal
from nova.http.sse_fanout import SseJournalFanOut


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("Nova SSE journal fan-out test FAILED: " + msg)
    print("  ok:", msg)


def _redis_port() raises -> Int:
    var getenv = Python.evaluate("lambda k, d: __import__('os').environ.get(k, d)")
    return Int(py=getenv("NOVA_REDIS_PORT", "6399"))


def _ids(journal_path: String, max_events: Int) raises -> String:
    """The journal's event ids, joined — order-sensitive, so we can read it."""
    var journal = SseJournal(journal_path, max_events)
    var events = journal.events()
    var out = ""
    for i in range(len(events)):
        if i > 0:
            out += ","
        out += events[i].id
    return out^


def _py_len(x: PythonObject) raises -> Int:
    return Int(py=Python.evaluate("lambda x: len(x)")(x))


# ── cases ─────────────────────────────────────────────────────────────────


def test_record_reaches_the_other_worker(host: String, port: Int) raises:
    """A record on A appears in B's journal once B pumps."""
    var a = RedisBus(host, port, "sj:basic")
    var b = RedisBus(host, port, "sj:basic")
    var fa = SseJournalFanOut(a^, "/tmp/nova_sj_a.journal", "sj.basic")
    var fb = SseJournalFanOut(b^, "/tmp/nova_sj_b.journal", "sj.basic")

    _assert(fa.record(SseEvent("hello", "chat", "1", -1)), "record broadcast")
    _assert(_ids("/tmp/nova_sj_a.journal", 1024) == "1", "A recorded locally")
    _assert(_ids("/tmp/nova_sj_b.journal", 1024) == "", "B knew nothing yet")

    _assert(fb.pump(300) == 1, "B absorbed exactly one remote record")
    _assert(_ids("/tmp/nova_sj_b.journal", 1024) == "1", "B now has the event")

    fa.close()
    fb.close()


def test_reconnect_replays_the_other_workers_events(
    host: String, port: Int
) raises:
    """The reason this module exists: replay after landing elsewhere.

    A client that reconnects onto worker B never talked to A, and B's
    journal was empty until now. Replaying before pumping would answer
    from a partial journal.
    """
    var a = RedisBus(host, port, "sj:replay")
    var b = RedisBus(host, port, "sj:replay")
    var fa = SseJournalFanOut(a^, "/tmp/nova_sj_ra.journal", "sj.replay")
    var fb = SseJournalFanOut(b^, "/tmp/nova_sj_rb.journal", "sj.replay")

    _ = fa.record(SseEvent("first", "chat", "1", -1))
    _ = fa.record(SseEvent("second", "chat", "2", -1))
    _ = fa.record(SseEvent("third", "chat", "3", -1))

    # Client last saw "1" — but on worker A. Worker B must still be able to
    # replay 2 and 3, which it only learns about by pumping first.
    var ch = SseChannel()
    var replayed = fb.replay_after("1", ch)
    _assert(replayed == 2, "reconnect onto B replays the 2 events after id 1")
    _assert(
        _ids("/tmp/nova_sj_rb.journal", 1024) == "1,2,3",
        "B's journal absorbed all three, in order",
    )

    fa.close()
    fb.close()


def test_own_record_is_not_applied_twice(host: String, port: Int) raises:
    """Our own subscription echoes the record back; it must not duplicate."""
    var bus = RedisBus(host, port, "sj:echo")
    var f = SseJournalFanOut(bus^, "/tmp/nova_sj_echo.journal", "sj.echo")

    _ = f.record(SseEvent("only once", "chat", "7", -1))
    _assert(f.pump(300) == 0, "pump applies nothing from our own publish")
    _assert(
        _ids("/tmp/nova_sj_echo.journal", 1024) == "7",
        "the journal still holds one copy",
    )
    f.close()


def test_events_without_id_are_not_broadcast(host: String, port: Int) raises:
    """An id-less event is not resumable, so it is not mirrored either."""
    var a = RedisBus(host, port, "sj:noid")
    var b = RedisBus(host, port, "sj:noid")
    var fa = SseJournalFanOut(a^, "/tmp/nova_sj_na.journal", "sj.noid")
    var fb = SseJournalFanOut(b^, "/tmp/nova_sj_nb.journal", "sj.noid")

    _assert(
        not fa.record(SseEvent("no id here", "", "", -1)),
        "id-less event is not broadcast",
    )
    _assert(
        _ids("/tmp/nova_sj_na.journal", 1024) == "",
        "and is not recorded locally either",
    )
    _assert(fb.pump(200) == 0, "the other worker absorbs nothing")
    fa.close()
    fb.close()


def test_other_topics_do_not_bleed_in(host: String, port: Int) raises:
    """Every topic shares one channel; the topic inside decides ownership."""
    var a = RedisBus(host, port, "sj:topics")
    var b = RedisBus(host, port, "sj:topics")
    var fa = SseJournalFanOut(a^, "/tmp/nova_sj_ta.journal", "sj.topic.a")
    var fb = SseJournalFanOut(b^, "/tmp/nova_sj_tb.journal", "sj.topic.b")

    _ = fa.record(SseEvent("mine", "chat", "1", -1))
    _ = fb.record(SseEvent("yours", "chat", "2", -1))
    _assert(fa.pump(300) == 0, "A ignores records published on B's topic")
    _assert(_ids("/tmp/nova_sj_ta.journal", 1024) == "1", "A kept only its own")
    _assert(_ids("/tmp/nova_sj_tb.journal", 1024) == "2", "B kept only its own")
    fa.close()
    fb.close()


def test_retention_applies_to_remote_records(host: String, port: Int) raises:
    """Records arriving from elsewhere are still bounded by retention."""
    var a = RedisBus(host, port, "sj:trim")
    var b = RedisBus(host, port, "sj:trim")
    var fa = SseJournalFanOut(a^, "/tmp/nova_sj_ka.journal", "sj.trim")
    var fb = SseJournalFanOut(b^, "/tmp/nova_sj_kb.journal", "sj.trim", 2)

    _ = fa.record(SseEvent("one", "chat", "1", -1))
    _ = fa.record(SseEvent("two", "chat", "2", -1))
    _ = fa.record(SseEvent("three", "chat", "3", -1))
    _assert(fb.pump(300) == 3, "all three absorbed")
    _assert(
        _ids("/tmp/nova_sj_kb.journal", 2) == "2,3",
        "the oldest was trimmed — retention wins over completeness",
    )
    fa.close()
    fb.close()


def test_nothing_arrives_without_a_pump(host: String, port: Int) raises:
    """Pulled delivery: a worker that never pumps stays behind."""
    var a = RedisBus(host, port, "sj:idle")
    var b = RedisBus(host, port, "sj:idle")
    var fa = SseJournalFanOut(a^, "/tmp/nova_sj_ia.journal", "sj.idle")
    var fb = SseJournalFanOut(b^, "/tmp/nova_sj_ib.journal", "sj.idle")

    _ = fa.record(SseEvent("unheard", "chat", "9", -1))
    # No pump on B: the record is on the bus, not in B's file.
    _assert(
        _ids("/tmp/nova_sj_ib.journal", 1024) == "",
        "a worker that never pumps never learns",
    )
    _assert(fb.pump(300) == 1, "one pump is what it takes")
    fa.close()
    fb.close()


def test_a_worker_that_was_down_stays_behind(host: String, port: Int) raises:
    """At-most-once: a record published while nobody listened is gone."""
    var a = RedisBus(host, port, "sj:missed")
    var fa = SseJournalFanOut(a^, "/tmp/nova_sj_ma.journal", "sj.missed")
    _ = fa.record(SseEvent("missed", "chat", "5", -1))
    fa.close()  # A goes away; its record was delivered to nobody.

    var b = RedisBus(host, port, "sj:missed")
    var fb = SseJournalFanOut(b^, "/tmp/nova_sj_mb.journal", "sj.missed")
    _assert(fb.pump(200) == 0, "no backlog for a worker that arrived late")
    _assert(
        _ids("/tmp/nova_sj_mb.journal", 1024) == "",
        "the missed event is not recoverable — at-most-once",
    )
    fb.close()


def test_payload_fidelity_and_foreign_topic_does_not_stop_pump(
    host: String, port: Int
) raises:
    """Fields must survive the hop intact, and a foreign record must not
    end the drain.

    Only ids were ever asserted on the receiving side.  ``data``,
    ``event_type`` and ``retry_ms`` ride in separate envelope slots
    precisely so they can be checked apart — flattening one into a
    constant, or swapping slots, is invisible to an ids-only assertion.
    And the cross-topic skip must be a ``continue``: one unrelated record
    on the shared channel may not stop the pump from absorbing the
    records queued behind it.
    """
    # One bus channel, three topics: the channel is the wire, the
    # envelope's topic field decides ownership.
    var a = RedisBus(host, port, "sj:fid")
    var c = RedisBus(host, port, "sj:fid")
    var d = RedisBus(host, port, "sj:fid")
    var fa = SseJournalFanOut(a^, "/tmp/nova_sj_fa.journal", "sj.foreign")
    var fc = SseJournalFanOut(c^, "/tmp/nova_sj_fc.journal", "sj.shared")
    var fd = SseJournalFanOut(d^, "/tmp/nova_sj_fd.journal", "sj.shared")

    # The introspection accessors describe this worker's own plumbing.
    _assert(fc.topic() == "sj.shared", "topic() reports the subscribed topic")
    _assert(
        fc.path() == "/tmp/nova_sj_fc.journal",
        "path() reports this worker's journal file",
    )

    # Publish the foreign record FIRST: the drain meets it before ours.
    _ = fa.record(SseEvent("foreign body", "chat", "90", -1))
    _assert(
        fc.record(SseEvent("payload body", "delta", "91", 2500)),
        "the shared-topic record is broadcast",
    )

    _assert(
        fd.pump(300) == 1,
        "the foreign record is skipped, not fatal: ours still gets through",
    )
    var journal = fd.journal()
    var events = journal.events()
    _assert(len(events) == 1, "exactly one event was absorbed")
    _assert(events[0].data == "payload body", "data survives the hop")
    _assert(
        events[0].event_type == "delta", "the event type is not flattened"
    )
    _assert(events[0].id == "91", "the id survives the hop")
    _assert(events[0].retry_ms == 2500, "retry_ms survives the hop, not -1")

    fa.close()
    fc.close()
    fd.close()


def _journal_files() raises -> List[String]:
    var out = List[String]()
    out.append("/tmp/nova_sj_a.journal")
    out.append("/tmp/nova_sj_b.journal")
    out.append("/tmp/nova_sj_ra.journal")
    out.append("/tmp/nova_sj_rb.journal")
    out.append("/tmp/nova_sj_echo.journal")
    out.append("/tmp/nova_sj_na.journal")
    out.append("/tmp/nova_sj_nb.journal")
    out.append("/tmp/nova_sj_ta.journal")
    out.append("/tmp/nova_sj_tb.journal")
    out.append("/tmp/nova_sj_ka.journal")
    out.append("/tmp/nova_sj_kb.journal")
    out.append("/tmp/nova_sj_ia.journal")
    out.append("/tmp/nova_sj_ib.journal")
    out.append("/tmp/nova_sj_ma.journal")
    out.append("/tmp/nova_sj_mb.journal")
    out.append("/tmp/nova_sj_fa.journal")
    out.append("/tmp/nova_sj_fc.journal")
    out.append("/tmp/nova_sj_fd.journal")
    return out^


def _cleanup() raises:
    """Start from empty journals: a leftover file would fake an event."""
    var paths = _journal_files()
    for i in range(len(paths)):
        try:
            remove(paths[i])
        except:
            pass


def main() raises:
    var host = "127.0.0.1"
    var port = _redis_port()
    _cleanup()

    test_record_reaches_the_other_worker(host, port)
    test_reconnect_replays_the_other_workers_events(host, port)
    test_own_record_is_not_applied_twice(host, port)
    test_events_without_id_are_not_broadcast(host, port)
    test_other_topics_do_not_bleed_in(host, port)
    test_retention_applies_to_remote_records(host, port)
    test_nothing_arrives_without_a_pump(host, port)
    test_a_worker_that_was_down_stays_behind(host, port)
    test_payload_fidelity_and_foreign_topic_does_not_stop_pump(host, port)

    _cleanup()
    print("SSE journal 跨进程接线测试全部通过")
