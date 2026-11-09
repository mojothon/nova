"""Durable SSE event journal: replay after a restart, not just a reconnect.

:class:`~nova.http.sse.SseReplayBuffer` covers the reconnect case — the
process is still alive, so history can live in memory. It cannot cover
the case that actually hurts in production: the process restarts (deploy,
crash, autoscaler) and every client reconnects with a ``Last-Event-ID``
that refers to a history nobody has. The buffer answers "fresh
connection, nothing to replay", and every client silently loses whatever
it missed.

``SseJournal`` keeps that history on disk instead::

    from nova.http.sse import SseJournal, sse_event_with_id, sse_resume_id

    var journal = SseJournal("/var/lib/myapp/sse.log", max_events=2048)

    # On connect: catch the client up from where it left off.
    journal.replay_after(sse_resume_id(req), ch)

    # On every event: tell the live listeners *and* remember it.
    journal.push_and_record(ch, sse_event_with_id("42", "payload"))

Format
------
One record per line, four tab-separated fields::

    <id>\\t<event type>\\t<retry ms>\\t<data>

with ``\\\\``, ``\\n``, ``\\r`` and ``\\t`` backslash-escaped inside each field,
so a multi-line ``data`` stays one line on disk. Parsing is deliberately
tolerant: a trailing line without its newline (the journal was killed
mid-write) is ignored rather than returned half-built, and a line that
does not split into four fields is skipped — a journal is a cache, and a
cache that throws is worse than one that forgets.

Retention
---------
``max_events`` records are kept (oldest dropped). Trimming rewrites the
file in place: Mojo's stdlib offers no atomic rename, so a kill during
the rewrite can leave a shorter journal. That is acceptable here — the
failure mode is "less history", not "wrong history" — and it is written
down so nobody has to rediscover it.

Concurrency
-----------
One writer process per file. With ``--workers N`` every worker would
append to the same file (and interleave its own view of the id
sequence), so give each worker its own path — or put the journal in a
shared store (``nova_starter`` uses a Redis list for exactly this). The
journal does not lock, and it does not pretend to.
"""

from std.collections import List

from flare.http.sse import SseChannel, SseEvent


comptime DEFAULT_JOURNAL_EVENTS: Int = 1024
"""Default retention: 1024 events (a few hundred KB for chat-sized payloads)."""

comptime _TAB: Int = 9
comptime _LF: Int = 10
comptime _CR: Int = 13
comptime _BACKSLASH: Int = 92
comptime _LOWER_N: Int = 110
comptime _LOWER_R: Int = 114
comptime _LOWER_T: Int = 116
comptime _MINUS: Int = 45


# ── byte helpers ──────────────────────────────────────────────────────────────
# Mojo strings are UTF-8 and have no indexing operator, so byte work goes
# through these three helpers rather than being re-derived per call site.


def _byte_at(s: String, i: Int) -> Int:
    """The byte at offset *i*, as an Int (Mojo has no byte indexing)."""
    return Int(s.unsafe_ptr().unsafe_offset(i)[])


def _slice(s: String, start: Int, end: Int) -> String:
    """The bytes ``[start, end)`` as a String."""
    return String(
        unsafe_from_utf8=Span[UInt8](
            unsafe_ptr=s.unsafe_ptr().unsafe_offset(start), length=end - start
        )
    )


def _needs_escaping(s: String) -> Bool:
    """Whether any byte in *s* would break a line-based, tab-separated record."""
    for i in range(s.byte_length()):
        var b = _byte_at(s, i)
        if b == _BACKSLASH or b == _LF or b == _CR or b == _TAB:
            return True
    return False


# ── field escaping ────────────────────────────────────────────────────────────


def _escape_field(s: String) -> String:
    """Escape a field so it survives one tab-separated line.

    Backslash, newline, carriage return and tab are the four characters
    that could break the format; everything else (any UTF-8 text
    included) is written as-is, so a journal stays greppable.
    """
    if not _needs_escaping(s):
        return s
    var out = String(capacity_bytes=s.byte_length() + 8)
    for i in range(s.byte_length()):
        var b = _byte_at(s, i)
        if b == _BACKSLASH:
            out += "\\\\"
        elif b == _LF:
            out += "\\n"
        elif b == _CR:
            out += "\\r"
        elif b == _TAB:
            out += "\\t"
        else:
            # Copy the byte, not the codepoint: UTF-8 text must come back
            # out unchanged, and `chr` on a byte >= 0x80 would re-encode
            # it as a two-byte sequence.
            out += _slice(s, i, i + 1)
    return out


def _unescape_field(s: String) -> String:
    """Undo :func:`_escape_field`. An unknown escape is kept verbatim."""
    var out = String(capacity_bytes=s.byte_length())
    var i = 0
    var n = s.byte_length()
    while i < n:
        if _byte_at(s, i) != _BACKSLASH or i + 1 >= n:
            out += _slice(s, i, i + 1)
            i += 1
            continue
        var nxt = _byte_at(s, i + 1)
        if nxt == _LOWER_N:
            out += "\n"
        elif nxt == _LOWER_R:
            out += "\r"
        elif nxt == _LOWER_T:
            out += "\t"
        elif nxt == _BACKSLASH:
            out += "\\"
        else:
            out += "\\"
            out += chr(nxt)
        i += 2
    return out


def _encode_record(ev: SseEvent) -> String:
    """Serialise an event to one journal line (newline included)."""
    return (
        _escape_field(ev.id)
        + "\t"
        + _escape_field(ev.event_type)
        + "\t"
        + String(ev.retry_ms)
        + "\t"
        + _escape_field(ev.data)
        + "\n"
    )


def _decode_record(line: String) raises -> SseEvent:
    """Parse one journal line back into an event.

    Raises:
        Error: if the line is not four fields wide. Callers use that to
            skip junk rather than to guess at it.
    """
    var bounds = List[Int]()
    bounds.append(-1)
    for i in range(line.byte_length()):
        if _byte_at(line, i) == _TAB:
            bounds.append(i)
    if len(bounds) != 4:
        raise Error("journal: malformed record (want 4 fields)")
    var bound_values = List[Int]()
    for i in range(len(bounds)):
        bound_values.append(bounds[i])
    var id_text = _slice(line, 0, bound_values[1])
    var type_text = _slice(
        line, bound_values[1] + 1, bound_values[2]
    )
    var retry_text = _slice(
        line, bound_values[2] + 1, bound_values[3]
    )
    var data_text = _slice(
        line, bound_values[3] + 1, line.byte_length()
    )
    var retry_ms = -1
    if retry_text != "-1" and retry_text.byte_length() > 0:
        retry_ms = _to_int(retry_text)
    return SseEvent(
        _unescape_field(data_text),
        _unescape_field(type_text),
        _unescape_field(id_text),
        retry_ms,
    )


# ── journal ───────────────────────────────────────────────────────────────────


struct SseJournal(Movable):
    """Append-only, file-backed history of id-carrying SSE events.

    Mirrors :class:`~nova.http.sse.SseReplayBuffer` on purpose — same
    "unknown id means full catch-up" semantics, same "an event without an
    id is not resumable" rule — so an application can swap one for the
    other without re-learning the contract. The difference is that this
    one survives ``systemctl restart``.
    """

    var _path: String
    var _max_events: Int

    def __init__(
        out self, path: String, max_events: Int = DEFAULT_JOURNAL_EVENTS
    ) raises:
        """Open (creating if needed) the journal at *path*.

        Args:
            path: Journal file path. One writer process per file; with
                ``--workers N``, give each worker its own.
            max_events: Retention, in events (oldest dropped first).

        Raises:
            Error: if *path* is empty, retention is not positive, or the
                file cannot be created.
        """
        if path.byte_length() == 0:
            raise Error("SseJournal: path must not be empty")
        if max_events <= 0:
            raise Error("SseJournal: max_events must be > 0")
        self._path = path
        self._max_events = max_events
        # Touch the file so a fresh journal reads as empty rather than
        # missing — and so a typo in the path fails at construction
        # instead of on the first event.
        var handle = open(path, "a")
        handle.close()

    def path(self) -> String:
        """The journal file path."""
        return self._path

    def max_events(self) -> Int:
        """Retention, in events."""
        return self._max_events

    def append(mut self, ev: SseEvent) raises:
        """Record an event. Events without an id are ignored.

        Same rule as :class:`~nova.http.sse.SseReplayBuffer`: an event
        with no id cannot be resumed, and storing it would only make the
        journal over-promise what a reconnection can recover.
        """
        if ev.id.byte_length() == 0:
            return
        var handle = open(self._path, "a")
        handle.write(_encode_record(ev))
        handle.close()
        self._trim_if_needed()

    def push_and_record(mut self, mut ch: SseChannel, ev: SseEvent) raises:
        """Push an event to live listeners and record it for later.

        The two halves belong together: an application that pushes now
        and records later will, sooner or later, do the first and forget
        the second. Taking the channel makes the pairing the only way to
        call it.
        """
        ch.push(ev.copy())
        self.append(ev)

    def replay_after(
        mut self, last_id: String, mut ch: SseChannel
    ) raises -> Int:
        """Replay everything after *last_id* onto *ch*, in order.

        Semantics (identical to :class:`~nova.http.sse.SseReplayBuffer`):

        - empty resume id: nothing replayed (fresh connection);
        - id found: the events after it;
        - id unknown (aged out of retention, or belonging to a previous
          process whose journal is gone): the whole journal, best effort.

        Args:
            last_id: The client's ``Last-Event-ID`` ("" = fresh).
            ch: Channel to replay into.

        Returns:
            How many events were replayed — worth logging when a client
            comes back and you want to know what it was caught up on.
        """
        if last_id.byte_length() == 0:
            return 0
        var events = self.events()
        var start = 0
        var found = False
        for i in range(len(events)):
            if events[i].id == last_id:
                start = i + 1
                found = True
                break
        if not found:
            start = 0  # expired/unknown id → best-effort full catch-up
        var replayed = 0
        for i in range(start, len(events)):
            ch.push(events[i].copy())
            replayed += 1
        return replayed

    def events(self) raises -> List[SseEvent]:
        """Read every intact record, oldest first.

        A trailing line without its newline — the journal was killed
        mid-write — is dropped, and so is any line that will not parse.
        """
        var out = List[SseEvent]()
        var text = self._read_text()
        var start = 0
        var i = 0
        var n = text.byte_length()
        while i < n:
            if _byte_at(text, i) != _LF:
                i += 1
                continue
            var line = _slice(text, start, i)
            start = i + 1
            i += 1
            if line.byte_length() == 0:
                continue
            try:
                out.append(_decode_record(line))
            except:
                continue
        # Whatever follows the last LF is an incomplete record; ignoring
        # it is the point — see the module docs on durability.
        return out^

    def size(self) raises -> Int:
        """Number of intact records currently in the journal."""
        var text = self._read_text()
        var count = 0
        var start = 0
        for i in range(text.byte_length()):
            if _byte_at(text, i) != _LF:
                continue
            if i > start:
                count += 1
            start = i + 1
        return count

    def latest_id(self) raises -> String:
        """The id of the newest record, or "" when the journal is empty.

        Useful for "where were we" logging, and for seeding a client that
        arrives with no resume id but should not receive the whole
        history.
        """
        var events = self.events()
        if len(events) == 0:
            return ""
        return events[len(events) - 1].id

    def clear(self) raises:
        """Drop every record (truncates the file)."""
        var handle = open(self._path, "w")
        handle.close()

    # ── internals ────────────────────────────────────────────────────────────

    def _read_text(self) raises -> String:
        var handle = open(self._path, "r")
        var text = handle.read()
        handle.close()
        return text

    def _trim_if_needed(mut self) raises:
        """Drop the oldest records past ``max_events``.

        Rewrites in place (no rename in Mojo's stdlib): a kill during the
        rewrite leaves a shorter journal, never a wrong one.
        """
        var events = self.events()
        if len(events) <= self._max_events:
            return
        var from_idx = len(events) - self._max_events
        var handle = open(self._path, "w")
        for i in range(from_idx, len(events)):
            handle.write(_encode_record(events[i]))
        handle.close()


def _to_int(s: String) -> Int:
    """Parse a decimal integer; 0 for anything unparsable.

    Journal-internal: ``retry_ms`` is the only numeric field, and a
    malformed one must not take the replay path down with it.
    """
    var value = 0
    var sign = 1
    var i = 0
    var n = s.byte_length()
    if n > 0 and _byte_at(s, 0) == _MINUS:
        sign = -1
        i = 1
    if i >= n:
        return 0
    for j in range(i, n):
        var d = _byte_at(s, j)
        if d < 48 or d > 57:
            return 0
        value = value * 10 + (d - 48)
    return value * sign
