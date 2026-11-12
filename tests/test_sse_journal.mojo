"""Tests for ``nova.http.sse_journal`` — SSE history that survives a restart.

The point of the journal is durability, so the tests are built around the
one thing an in-memory ``SseReplayBuffer`` cannot do: the writer goes away
(a new process, a deploy, a crash) and a *different* reader picks the
history back up from disk. Every case that matters is therefore written
as "append with one journal, read with another".

Also covered: what the journal refuses to promise (id-less events are not
resumable, so they are not stored), what it does to hostile payloads
(newlines, tabs, backslashes), and what it does when killed mid-write (a
half-finished record is dropped, not served).
"""

from std.collections import List
from std.os import remove

from nova.http.cancel import Cancel
from nova.http.sse import (
    DEFAULT_JOURNAL_EVENTS,
    SseChannel,
    SseEvent,
    SseJournal,
    sse_event_with_id,
)
from nova.testing.check import check


# ── helpers ───────────────────────────────────────────────────────────────────


def _path(tag: String) -> String:
    """A per-case journal path under /tmp (tests never touch the repo)."""
    return "/tmp/nova_sse_journal_" + tag + ".log"


def _fresh(tag: String, max_events: Int = DEFAULT_JOURNAL_EVENTS) raises -> SseJournal:
    """A journal over an empty file — previous runs must not leak in."""
    var path = _path(tag)
    try:
        remove(path)
    except:
        pass
    return SseJournal(path, max_events=max_events)


def _bytes_to_str(bytes: List[UInt8]) raises -> String:
    var s = String(capacity_bytes=len(bytes) + 1)
    var p = bytes.unsafe_ptr()
    for i in range(len(bytes)):
        s += chr(Int(p[unsafe_offset=i]))
    return s


def _drain(mut ch: SseChannel) raises -> List[String]:
    """Read everything queued on the channel, as wire text.

    The channel is closed first: ``next()`` on an open channel blocks
    until another event arrives, and these tests are not producing any.
    Closing still lets the queued chunks out before it reports None.
    """
    ch.close()
    var out = List[String]()
    while True:
        var next_chunk = ch.next(Cancel.never())
        if next_chunk is None:
            break
        out.append(_bytes_to_str(next_chunk.value()))
    return out^


def _contains(haystack: String, needle: String) -> Bool:
    return haystack.find(needle) != -1


# ── tests ─────────────────────────────────────────────────────────────────────


def test_records_survive_a_restart() raises:
    """Append with one journal, replay with another: the whole point."""
    var path = _path("restart")
    var writer = _fresh("restart")
    writer.append(sse_event_with_id("1", "first"))
    writer.append(sse_event_with_id("2", "second"))
    writer.append(sse_event_with_id("3", "third"))
    check(writer.size() == 3, "writer should hold three records")

    # The process dies here; nothing of `writer` survives but the file.
    var reader = SseJournal(path)
    check(
        reader.size() == 3,
        "a new journal over the same file should see three records, got "
        + String(reader.size()),
    )
    var ch = SseChannel()
    var replayed = reader.replay_after("1", ch)
    check(replayed == 2, "replay after '1' should return two events")
    var frames = _drain(ch)
    check(len(frames) == 2, "two frames should reach the channel")
    check(_contains(frames[0], "data: second"), "first replay should be 'second'")
    check(_contains(frames[1], "data: third"), "second replay should be 'third'")
    check(_contains(frames[1], "id: 3"), "replayed events keep their id")


def test_fresh_connection_replays_nothing() raises:
    """No resume id means no history — otherwise every new tab gets spam."""
    var journal = _fresh("fresh")
    journal.append(sse_event_with_id("1", "a"))
    var ch = SseChannel()
    var replayed = journal.replay_after("", ch)
    check(replayed == 0, "an empty resume id must replay nothing")
    check(len(_drain(ch)) == 0, "the channel must stay empty")


def test_unknown_id_is_full_catchup() raises:
    """An id that aged out (or came from a previous deploy) replays all.

    Mirrors ``SseReplayBuffer``: losing the exact resume point is not a
    reason to serve nothing when "everything we still have" is the better
    answer.
    """
    var journal = _fresh("unknown")
    journal.append(sse_event_with_id("1", "a"))
    journal.append(sse_event_with_id("2", "b"))
    var ch = SseChannel()
    var replayed = journal.replay_after("9999", ch)
    check(replayed == 2, "unknown id should trigger full catch-up")
    var frames = _drain(ch)
    check(_contains(frames[0], "data: a"), "catch-up should start at the oldest")


def test_id_less_events_are_not_recorded() raises:
    """An event with no id cannot be resumed, so it is not stored."""
    var journal = _fresh("noid")
    journal.append(SseEvent("no id here", "", "", -1))
    journal.append(sse_event_with_id("1", "has id"))
    check(journal.size() == 1, "only the id-carrying event is a record")
    check(journal.latest_id() == "1", "latest id should be the stored one")


def test_retention_drops_oldest_first() raises:
    """A bounded journal: the oldest fall off, not the newest."""
    var journal = _fresh("trim", max_events=2)
    journal.append(sse_event_with_id("1", "a"))
    journal.append(sse_event_with_id("2", "b"))
    journal.append(sse_event_with_id("3", "c"))
    check(journal.size() == 2, "retention should keep exactly two records")
    check(journal.latest_id() == "3", "the newest event must survive trimming")

    var ch = SseChannel()
    var replayed = journal.replay_after("1", ch)
    check(replayed == 2, "an id that was trimmed replays what is left")
    var frames = _drain(ch)
    check(len(frames) == 2, "two frames after trimming")
    check(_contains(frames[0], "data: b"), "oldest survivor should be 'b'")
    check(_contains(frames[1], "data: c"), "newest survivor should be 'c'")


def test_multiline_data_and_metadata_roundtrip() raises:
    """Multi-line data, event type and retry all survive the file."""
    var journal = _fresh("multiline")
    var ev = SseEvent("line one\nline two", "chat", "7", 2500)
    journal.append(ev)

    var reader = SseJournal(_path("multiline"))
    var events = reader.events()
    check(len(events) == 1, "one record should come back")
    check(
        events[0].data == "line one\nline two",
        "multi-line data should round-trip, got " + events[0].data,
    )
    check(events[0].event_type == "chat", "event type should round-trip")
    check(events[0].id == "7", "id should round-trip")
    check(events[0].retry_ms == 2500, "retry should round-trip")


def test_hostile_payloads_roundtrip() raises:
    """Tabs, newlines, backslashes and UTF-8 all come back byte-exact.

    The journal is a line format, so anything that could forge a field
    boundary has to be escaped — and unescaped on the way back out.
    """
    var journal = _fresh("hostile")
    var payloads = List[String]()
    payloads.append("a\tb")  # a tab: the field separator
    payloads.append("back\\slash")  # a backslash: the escape character
    payloads.append("cr\rhere")  # a carriage return
    payloads.append("ends with newline\n")  # trailing newline
    payloads.append("emoji 🎉 and ünïcode")
    for i in range(len(payloads)):
        journal.append(sse_event_with_id("id" + String(i), payloads[i]))

    var reader = SseJournal(_path("hostile"))
    var got = reader.events()
    check(len(got) == len(payloads), "every hostile payload should be stored")
    for i in range(len(payloads)):
        check(
            got[i].data == payloads[i],
            "payload " + String(i) + " changed: " + got[i].data,
        )
        check(got[i].id == "id" + String(i), "id " + String(i) + " changed")


def test_truncated_tail_is_ignored() raises:
    """A record cut short by a kill mid-write is dropped, not served."""
    var journal = _fresh("truncated")
    journal.append(sse_event_with_id("1", "a"))
    journal.append(sse_event_with_id("2", "b"))

    # Simulate the tail of a write that never finished: no newline.
    var handle = open(_path("truncated"), "a")
    handle.write("3\tevt\t-1\thalf-written")
    handle.close()

    var reader = SseJournal(_path("truncated"))
    check(
        reader.size() == 2,
        "the half-written record must not be counted, got "
        + String(reader.size()),
    )
    check(reader.latest_id() == "2", "latest id must ignore the torn record")


def test_garbage_lines_are_skipped() raises:
    """A line that is not four fields is skipped rather than guessed at."""
    var journal = _fresh("garbage")
    journal.append(sse_event_with_id("1", "a"))
    var handle = open(_path("garbage"), "a")
    handle.write("not-a-record-at-all\n")
    handle.close()
    var reader = SseJournal(_path("garbage"))
    check(reader.size() == 2, "the junk line is still a line; size counts it")
    check(len(reader.events()) == 1, "but only the real record parses")


def test_clear_empties_the_journal() raises:
    """Clear() truncates the file: no records, no latest id."""
    var journal = _fresh("clear")
    journal.append(sse_event_with_id("1", "a"))
    journal.append(sse_event_with_id("2", "b"))
    check(journal.size() == 2, "two records before clearing")
    journal.clear()
    check(journal.size() == 0, "no records after clearing")
    check(journal.latest_id() == "", "no latest id after clearing")


def test_push_and_record_does_both_halves() raises:
    """Push_and_record() emits live *and* persists — the pairing is the API."""
    var journal = _fresh("pushrecord")
    var ch = SseChannel()
    journal.push_and_record(ch, sse_event_with_id("1", "live"))
    journal.push_and_record(ch, sse_event_with_id("2", "and remembered"))

    var frames = _drain(ch)
    check(len(frames) == 2, "both events should reach the live channel")
    check(_contains(frames[0], "data: live"), "first frame should be 'live'")
    check(journal.size() == 2, "both events should be on disk too")


def test_construction_rejects_nonsense() raises:
    """An empty path or a non-positive retention fails at construction."""
    var bad_path = False
    try:
        _ = SseJournal("")
    except:
        bad_path = True
    check(bad_path, "an empty path must be rejected")

    var bad_retention = False
    try:
        _ = SseJournal(_path("badretention"), max_events=0)
    except:
        bad_retention = True
    check(bad_retention, "max_events = 0 must be rejected")


def test_defaults_and_accessors() raises:
    """Path and retention are readable, and the default retention is sane."""
    var journal = _fresh("accessors")
    check(journal.path() == _path("accessors"), "path should be readable")
    check(journal.max_events() == DEFAULT_JOURNAL_EVENTS, "default retention")
    var sized = SseJournal(_path("accessors2"), max_events=7)
    check(sized.max_events() == 7, "explicit retention should be readable")


# ── main dispatch ─────────────────────────────────────────────────────────────


def test_escape_edges_and_retry_parsing() raises:
    """Unknown escapes survive verbatim, and retry parses strictly.

    The escape table has exactly four members; anything else after a
    backslash is *kept verbatim* — dropping the backslash would
    silently rewrite data nobody asked to change.  ``retry_ms`` parses
    signed decimals only: a negative value round-trips through the
    file, and garbage digits become 0 rather than the digits before
    the junk.
    """
    var journal = _fresh("escape-edges")
    journal.append(SseEvent("keep \\q verbatim", "a\\tb", "id\\x", -500))
    var reader = SseJournal(_path("escape-edges"))
    var events = reader.events()
    check(len(events) == 1, "hostile metadata still forms one record")
    check(
        events[0].data == "keep \\q verbatim",
        "an unknown escape is kept verbatim, got " + events[0].data,
    )
    check(
        events[0].event_type == "a\\tb",
        "the type field escapes too, got " + events[0].event_type,
    )
    check(
        events[0].id == "id\\x",
        "the id field escapes too, got " + events[0].id,
    )
    check(
        events[0].retry_ms == -500,
        "retry parses signed, got " + String(events[0].retry_ms),
    )

    # Garbage digits in the retry slot: 0, not a partial parse.
    # The unknown-escape branch is only reachable from a *foreign* line —
    # append() doubles every backslash first — so this line is written
    # by hand, the way a foreign writer or a manual repair would.
    var handle = open(_path("escape-edges"), "a")
    handle.write("g1\tevt\t12x\tjunk-retry\n")
    handle.write("x9\tevt\t-1\tpath \\q data\n")
    handle.close()
    var reader2 = SseJournal(_path("escape-edges"))
    var evs = reader2.events()
    check(
        evs[len(evs) - 2].retry_ms == 0,
        "garbage retry digits parse as 0, not partially, got "
        + String(evs[len(evs) - 2].retry_ms),
    )
    check(
        evs[len(evs) - 1].data == "path \\q data",
        "a foreign line's unknown escape is kept verbatim, got "
        + evs[len(evs) - 1].data,
    )
    print("[PASS] escape_edges_and_retry_parsing")


def main() raises:
    var tests = List[String]()
    tests.append("records survive a restart")
    tests.append("fresh connection replays nothing")
    tests.append("unknown id is full catchup")
    tests.append("id less events are not recorded")
    tests.append("retention drops oldest first")
    tests.append("multiline data and metadata roundtrip")
    tests.append("hostile payloads roundtrip")
    tests.append("truncated tail is ignored")
    tests.append("garbage lines are skipped")
    tests.append("clear empties the journal")
    tests.append("push and record does both halves")
    tests.append("construction rejects nonsense")
    tests.append("defaults and accessors")
    tests.append("escape edges and retry parsing")

    var passed = 0
    var total = len(tests)
    for name in tests:
        try:
            if name == "records survive a restart":
                test_records_survive_a_restart()
            elif name == "fresh connection replays nothing":
                test_fresh_connection_replays_nothing()
            elif name == "unknown id is full catchup":
                test_unknown_id_is_full_catchup()
            elif name == "id less events are not recorded":
                test_id_less_events_are_not_recorded()
            elif name == "retention drops oldest first":
                test_retention_drops_oldest_first()
            elif name == "multiline data and metadata roundtrip":
                test_multiline_data_and_metadata_roundtrip()
            elif name == "hostile payloads roundtrip":
                test_hostile_payloads_roundtrip()
            elif name == "truncated tail is ignored":
                test_truncated_tail_is_ignored()
            elif name == "garbage lines are skipped":
                test_garbage_lines_are_skipped()
            elif name == "clear empties the journal":
                test_clear_empties_the_journal()
            elif name == "push and record does both halves":
                test_push_and_record_does_both_halves()
            elif name == "construction rejects nonsense":
                test_construction_rejects_nonsense()
            elif name == "defaults and accessors":
                test_defaults_and_accessors()
            elif name == "escape edges and retry parsing":
                test_escape_edges_and_retry_parsing()
            passed += 1
            print("[PASS] " + name)
        except e:
            print("[FAIL] " + name + " — " + String(e))

    print()
    print("Results:", String(passed), "/", String(total), "passed")
    if passed < total:
        raise Error("Some SSE journal tests failed")
