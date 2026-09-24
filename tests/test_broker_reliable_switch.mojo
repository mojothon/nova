"""TaskBroker's reliable switch (V2-17, 3.2.0) — one API, two paths.

Requires a running ``redis-server`` (``tests/run_tests.sh`` starts a
throwaway one for section 112 on port 6399; override with
``NOVA_REDIS_PORT``).

What this pins:

- An ordinary broker is **unchanged**: ``enqueue``/``consume`` still mean
  LPUSH/BRPOP, a consumed task is gone (``pending()`` drops to 0) and
  never enters the in-flight list. That last assertion is the tripwire
  for the switch itself — if the default ever moves, this goes red before
  a user could notice.
- A broker built with ``reliable=True`` serves the *same* method names
  from the reserve/ack path: ``enqueue`` stores a body and publishes an
  id, ``consume`` reserves instead of deleting, ``retry_or_dlq`` accounts
  through ``fail_reliable``, ``pending`` counts the ready list, and
  ``flush`` clears both key spaces.
- The two key spaces do not alias: what one broker enqueues is invisible
  to the other's counters.

Deliberately not asserted: that the *default* is reliable. It is not, and
flipping it is the breaking half of V2-17, reserved for the next MAJOR.
"""

from std.python import Python, PythonObject

from nova.tasks import TaskBroker


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("reliable switch test FAILED: " + msg)
    print("  ok:", msg)


def _redis_port() raises -> Int:
    var getenv = Python.evaluate("lambda k, d: __import__('os').environ.get(k, d)")
    return Int(py=getenv("NOVA_REDIS_PORT", "6399"))


def _sleep(sec: Float64) raises:
    _ = Python.import_module("time").sleep(sec)


def _payload() raises -> PythonObject:
    var p = Python.evaluate("lambda: dict()")()
    p["type"] = "email"
    return p


def main() raises:
    var host = "127.0.0.1"
    var port = _redis_port()
    var queue = "test:reliable_switch"

    var plain = TaskBroker.connect(host, port)
    var safe = TaskBroker.connect(host, port, reliable=True)
    _assert(plain.ping(), "redis reachable")
    plain.flush(queue)
    safe.flush_reliable(queue)

    # ── 1. the default did not move ──────────────────────────────────────
    _assert(not plain.is_reliable(), "default broker reports not-reliable")
    _ = plain.enqueue(queue, _payload())
    _assert(plain.pending(queue) == 1, "default: enqueue lands on the plain queue")
    _assert(safe.pending_reliable(queue) == 0, "default: reliable side untouched")
    var taken = plain.consume(queue, 1)
    _assert(taken is not None, "default: consume returns the task")
    _assert(plain.pending(queue) == 0, "default: the consumed task is gone")
    _assert(plain.inflight(queue) == 0, "default: it never enters the flight list")

    # ── 2. reliable=True, through the same method names ──────────────────
    _assert(safe.is_reliable(), "reliable=True is reported back")
    var task_id = safe.enqueue(queue, _payload())
    _assert(safe.pending(queue) == 1, "reliable: enqueue works under the plain name")
    _assert(safe.pending_reliable(queue) == 1, "reliable: it went to the ready list")
    _assert(plain.pending(queue) == 0, "reliable: the plain queue stays empty")

    var first = safe.consume(queue, 1, 1)  # 1s visibility: expiry is quick
    _assert(first is not None, "reliable: consume returns the task")
    _assert(safe.inflight(queue) == 1, "reliable: the task survives being taken")
    _assert(safe.pending(queue) == 0, "reliable: it left the ready list")

    # Nobody acked it — once the lease expires the same id comes back.
    _sleep(1.2)
    _assert(safe.reclaim_expired(queue) >= 1, "reliable: the expired lease is reclaimed")
    var second = safe.consume(queue, 1, 30)
    _assert(second is not None, "reliable: the task is visible again")
    var redelivered = second.value().copy()
    _assert(redelivered.id == task_id, "reliable: it is the same task, not a copy")

    _assert(safe.ack(redelivered), "reliable: ack succeeds")
    _assert(safe.inflight(queue) == 0, "reliable: ack leaves the flight list")

    # ── 3. retry_or_dlq accounts through fail_reliable ───────────────────
    _ = safe.enqueue(queue, _payload(), max_attempts=1)
    var doomed = safe.consume(queue, 1, 30)
    _assert(doomed is not None, "reliable: the doomed task is reserved")
    var failed = doomed.value().copy()
    _assert(safe.retry_or_dlq(failed, "boom"), "reliable: retry_or_dlq dead-letters it")
    _assert(safe.dlq_size(queue) == 1, "reliable: it landed on the shared DLQ")
    _assert(safe.inflight(queue) == 0, "reliable: and left the flight list")

    # ── 4. flush clears both key spaces ──────────────────────────────────
    _ = safe.enqueue(queue, _payload())
    safe.flush(queue)
    _assert(safe.pending_reliable(queue) == 0, "reliable: flush clears the ready list")
    _assert(safe.inflight(queue) == 0, "reliable: flush clears the flight list")

    plain.flush(queue)
    safe.flush_reliable(queue)
    print("")
    print("task broker reliable switch: all assertions passed")
