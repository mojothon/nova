"""Per-route concurrency gates: backpressure for slow endpoints.

A reactor serves its connections one at a time, so N concurrent requests
against a 200 ms endpoint occupy the reactor for N * 200 ms and every fast
route queues behind them.  A ConcurrencyGate caps how many requests of one
route may be in flight at once; the rest are rejected immediately with 503
plus Retry-After instead of queueing.

This is the cheap half of the slow-handler story: no threads, no Python,
no reactor changes, just a counter checked before dispatch.  It complements
(not replaces) offloading: the gate keeps the fast path alive, offloading
keeps the slow path off the reactor entirely.

The in-flight counter is a heap Int64 shared by every copy of the gate (a
Router is moved around but its gates must stay the same object).  It is
deliberately never freed: gates live as long as the process, and freeing on
copy would double-free.
"""

from std.atomic import Atomic, Ordering
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc


struct ConcurrencyGate(Copyable, ImplicitlyCopyable, Movable):
    """Admission counter for one route.

    A gate with limit <= 0 is disabled: try_acquire always succeeds and
    in_flight stays 0.  That is the default for every route, so registering
    a gate is opt-in per route.

    Fields:
        limit: Maximum in-flight requests; <= 0 disables the gate.
        counter: Heap cell holding the current in-flight count.  Copies of
            a gate share it (the pointer is copied, not the cell).
    """

    var limit: Int
    var counter: Pointer[Int64, MutUntrackedOrigin]

    def __init__(out self, limit: Int):
        """Create a gate admitting at most *limit* concurrent requests."""
        self.limit = limit
        self.counter = unsafe_alloc[Int64](1)
        self.counter[] = Int64(0)

    def __init__(out self, *, copy: Self):
        self.limit = copy.limit
        self.counter = copy.counter

    def __init__(out self, *, deinit move: Self):
        self.limit = move.limit
        self.counter = move.counter

    def enabled(self) -> Bool:
        """True when this route has an admission limit."""
        return self.limit > 0

    def try_acquire(self) -> Bool:
        """Reserve one slot.

        Returns True when the request may proceed; the caller must then
        call release() when it finishes.  Returns False when the route is
        saturated, in which case the caller should answer 503.
        """
        if self.limit <= 0:
            return True
        var prev = Int(self._add(1))
        if prev < self.limit:
            return True
        # Over the limit: undo our own increment so the counter stays an
        # accurate in-flight count for the next caller.
        _ = self._add(-1)
        return False

    def release(self):
        """Give back one slot.  A no-op for disabled gates."""
        if self.limit <= 0:
            return
        _ = self._add(-1)

    def in_flight(self) -> Int:
        """Current in-flight count (0 for disabled gates)."""
        if self.limit <= 0:
            return 0
        return Int(self.counter[])

    def _ptr(self) -> Pointer[Scalar[DType.int64], MutUntrackedOrigin]:
        """The counter as an atomic-accessible pointer."""
        return self.counter.unsafe_bitcast[Scalar[DType.int64]]()

    def _add(self, delta: Int) -> Int64:
        """fetch_add delta and return the previous value."""
        return Atomic[DType.int64].fetch_add[ordering=Ordering.RELAXED](
            self._ptr(), Int64(delta)
        )