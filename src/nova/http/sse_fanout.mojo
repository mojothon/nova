"""Cross-worker fan-out for :class:`~nova.http.sse_journal.SseJournal`.

``SseJournal`` is file-backed and, under ``--workers N``, deliberately
one file per worker: two processes appending to one file would interleave
records.  The cost is that a journal only knows what *its* worker saw, so
a client that reconnects — and lands on a different worker, which is what
the kernel's connection distribution decides — gets a replay from a
journal that never heard the other workers' events.  The very thing a
journal exists to survive is then lost to a restart of something else.

This module closes that by mirroring records over a bus:

::

    from nova.events import RedisBus
    from nova.http import SseJournalFanOut

    var fanout = SseJournalFanOut(RedisBus("127.0.0.1", 6379), "/tmp/sse-a.journal")

    # where the worker would have called journal.append(ev):
    fanout.record(ev)                      # local + broadcast

    # on (re)connect, before replaying — this is the part that matters:
    _ = fanout.replay_after(last_id, ch^)  # drains remote records first

Every worker keeps writing only its own file, so there is still no
concurrent append; each file simply converges on the whole stream.  A
reconnect therefore replays the union of what every worker saw, whichever
worker it lands on.

**Bound to RedisBus, and the reason is not preference.**  Delivery has to
end up back in a *Mojo* object (the journal).  ``CrossProcessBus``
receives on a Python thread that calls Python handlers directly — there
is no point in that path where a message could be handed to Mojo state,
so it cannot serve here.  ``RedisBus.read_envelope`` exists precisely for
this: it reads without dispatching.

**Delivery is still pulled**, same as the bus underneath: a record waits
until something calls :meth:`pump` (or :meth:`replay_after`, which pumps
first).  For a journal that is close to free — the moment a journal is
consulted is exactly the moment it should be up to date — but a worker
that is never asked for a replay does fall behind, and its file stays a
partial view until then.  See the module docstring of
:mod:`nova.events.redis_bus` for why there is no thread doing this.

**Still at-most-once.**  A worker that is down when the record goes out
misses it permanently, so a long outage leaves a gap in its file that no
later pump will fill.
"""

from std.python import Python, PythonObject

from nova.events.redis_bus import RedisBus
from nova.http.sse import (
    DEFAULT_JOURNAL_EVENTS,
    SseChannel,
    SseEvent,
    SseJournal,
)


struct SseJournalFanOut(Movable):
    """Mirror one worker's SSE journal onto the others.

    Holds the journal by *path*, not by instance: the file is the state,
    and each call opens it the way ``SseJournal`` itself does.  That keeps
    ownership boring — nothing here can outlive or alias a journal the
    caller is still using.
    """

    var _bus: RedisBus
    var _journal_path: String
    var _max_events: Int
    var _topic: String
    var _origin: String
    var _json: PythonObject

    def __init__(
        out self,
        var bus: RedisBus,
        journal_path: String,
        topic: String = "sse.journal",
        max_events: Int = DEFAULT_JOURNAL_EVENTS,
    ) raises:
        """Mirror the journal at *journal_path* over *bus*.

        Args:
            bus: Transport; consumed and owned here.
            journal_path: This worker's journal file (one per worker, as
                ``SseJournal`` requires).
            topic: Bus topic for journal records.  Workers only mirror
                each other when they agree on it.
            max_events: Journal retention, applied locally on every
                record — including records that arrive from other
                workers.

        Raises:
            Error: if *journal_path* is empty or cannot be created (the
                journal is opened once here so a bad path fails now
                rather than at the first event).
        """
        self._bus = bus^
        self._journal_path = journal_path
        self._max_events = max_events
        self._topic = topic
        self._json = Python.import_module("json")
        # Identity of this worker, so records we published are not applied
        # twice when our own subscription hands them back.
        self._origin = String(
            Python.import_module("uuid").uuid4().hex
        )
        _ = SseJournal(journal_path, max_events)  # fail fast on a bad path

    # ── introspection ────────────────────────────────────────────────

    def path(self) -> String:
        """This worker's journal file."""
        return self._journal_path

    def topic(self) -> String:
        """The bus topic records travel on."""
        return self._topic

    def journal(self) raises -> SseJournal:
        """A journal handle on the same file (for reading it back)."""
        return SseJournal(self._journal_path, self._max_events)

    # ── recording ────────────────────────────────────────────────────

    def record(mut self, ev: SseEvent) raises -> Bool:
        """Record *ev* locally and broadcast it; True when broadcast.

        Events without an id are neither recorded nor sent — the same rule
        as ``SseJournal.append``, and for the same reason: an event with
        no id cannot be resumed, so mirroring it would only make the
        other workers' journals promise a replay they cannot deliver.
        """
        if ev.id.byte_length() == 0:
            return False
        var journal = SseJournal(self._journal_path, self._max_events)
        journal.append(ev)

        # Fields travel explicitly rather than as an encoded journal line:
        # the journal's own record format is its business, and pinning the
        # wire format to it would make either one unchangeable alone.
        var payload = Python.dict()
        payload[PythonObject("o")] = PythonObject(self._origin)
        payload[PythonObject("i")] = PythonObject(ev.id)
        payload[PythonObject("t")] = PythonObject(ev.event_type)
        payload[PythonObject("r")] = PythonObject(ev.retry_ms)
        payload[PythonObject("d")] = PythonObject(ev.data)
        _ = self._bus.publish(self._topic, payload)
        return True

    # ── delivery ─────────────────────────────────────────────────────

    def pump(mut self, timeout_ms: Int = 100) raises -> Int:
        """Absorb remote records into this journal; count applied.

        Ends on the first quiet window of *timeout_ms*, so "everything
        sent so far" is one call rather than a guess.  Records we
        published ourselves are skipped: our own subscription echoes them
        back, and the local copy is already there.
        """
        var journal = SseJournal(self._journal_path, self._max_events)
        var applied = 0
        while True:
            var raw = self._bus.read_envelope(timeout_ms)
            if raw is None:
                break
            var envelope = self._json.loads(PythonObject(raw.value()))
            # Every topic shares one Redis channel, so the topic inside the
            # envelope is what makes a message ours.
            if String(envelope[PythonObject("t")]) != self._topic:
                continue
            var decoded = envelope[PythonObject("p")]
            if String(decoded[PythonObject("o")]) == self._origin:
                continue
            journal.append(
                SseEvent(
                    String(decoded[PythonObject("d")]),
                    String(decoded[PythonObject("t")]),
                    String(decoded[PythonObject("i")]),
                    Int(py=decoded[PythonObject("r")]),
                )
            )
            applied += 1
        return applied

    def replay_after(
        mut self, last_id: String, mut ch: SseChannel, pump_ms: Int = 100
    ) raises -> Int:
        """Pump, then replay onto *ch*; returns events replayed.

        The pump is the whole point of this method existing: a reconnect
        may have landed on a worker that never saw the earlier events, and
        replaying before absorbing remote records would answer from a
        partial journal.  Ordering is preserved because records are
        appended in arrival order and the journal replays oldest first.
        """
        _ = self.pump(pump_ms)
        var journal = SseJournal(self._journal_path, self._max_events)
        return journal.replay_after(last_id, ch)

    def close(mut self):
        """Release the bus connection (idempotent)."""
        self._bus.close()
