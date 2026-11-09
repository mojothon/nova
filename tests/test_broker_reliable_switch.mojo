"""TaskBroker's reliable switch (V2-17, 3.2.0) — one API, two paths.

Requires a running ``redis-server`` (``tests/run_tests.sh`` starts a
throwaway one for section 112 on port 6399; override with
``NOVA_REDIS_PORT``).

What this pins:

- **The default is reliable (4.0.0)**: ``TaskBroker.connect(host, port)``
  with no argument reserves instead of popping. That assertion is the
  tripwire for the switch — if the default ever moves back, this goes red
  before a user could notice.
- ``reliable=False`` is still the old broker: ``enqueue``/``consume`` mean
  LPUSH/BRPOP, a consumed task is gone (``pending()`` drops to 0) and
  never enters the in-flight list.
- A broker built with ``reliable=True`` serves the *same* method names
  from the reserve/ack path: ``enqueue`` stores a body and publishes an
  id, ``consume`` reserves instead of deleting, ``retry_or_dlq`` accounts
  through ``fail_reliable``, ``pending`` counts the ready list, and
  ``flush`` clears both key spaces.
- **``QueueWorker`` acknowledges on a reliable broker** (4.0.0): now that
  the default reserves, a worker that stays silent would watch every task
  come back when its lease expires. The assertion here is ``inflight()``
  dropping to 0 — without the ack the task sits there instead.
- The two key spaces do not alias: what one broker enqueues is invisible
  to the other's counters.

The flip is the breaking half of V2-17: before 4.0.0 the default was
pop-and-forget, so a task that used to vanish when a worker was killed
mid-handler now comes back when its lease expires.
"""

from std.python import Python, PythonObject

from nova.tasks.broker import TaskBroker, TaskMessage, QueueWorker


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


def _ok_handler(msg: TaskMessage) raises -> Bool:
    return True


def main() raises:
    var host = "127.0.0.1"
    var port = _redis_port()
    var queue = "test:reliable_switch"

    # ``plain`` names the old path explicitly: since 4.0.0 the default
    # *is* reliable, so pop-and-forget has to be asked for.
    var plain = TaskBroker.connect(host, port, reliable=False)
    var safe = TaskBroker.connect(host, port, reliable=True)
    _assert(plain.ping(), "redis reachable")
    plain.flush(queue)
    safe.flush_reliable(queue)

    # ── 1. the default moved (4.0.0) ─────────────────────────────────────
    var defaulted = TaskBroker.connect(host, port)
    _assert(
        defaulted.is_reliable(),
        "a broker built with no argument is reliable (4.0.0)",
    )
    defaulted.close()

    # ── 1b. reliable=False still means pop-and-forget ────────────────────
    _assert(not plain.is_reliable(), "reliable=False is reported back")
    _ = plain.enqueue(queue, _payload())
    _assert(plain.pending(queue) == 1, "plain: enqueue lands on the plain queue")
    _assert(safe.pending_reliable(queue) == 0, "plain: reliable side untouched")
    var taken = plain.consume(queue, 1)
    _assert(taken is not None, "plain: consume returns the task")
    _assert(plain.pending(queue) == 0, "plain: the consumed task is gone")
    _assert(plain.inflight(queue) == 0, "plain: it never enters the flight list")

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

    # ── 5. QueueWorker acknowledges on a reliable broker (4.0.0) ─────────
    # The handler returning True used to mean "it is gone": on the plain
    # path BRPOP had already removed it. A reserved task needs the ack, or
    # the lease expires and the same work is handed out again.
    var work = TaskBroker.connect(host, port, reliable=True)
    var probe = TaskBroker.connect(host, port, reliable=True)
    _ = work.enqueue(queue, _payload())
    var worker = QueueWorker(work^, "reliable-switch")
    _assert(
        worker.process_once(queue, _ok_handler, timeout_sec=1),
        "reliable: QueueWorker processed the task",
    )
    _assert(probe.inflight(queue) == 0, "reliable: QueueWorker acknowledged it")
    _assert(probe.pending(queue) == 0, "reliable: and it did not go back to ready")
    probe.close()

    # ── 6. reconnect: a dead socket must be re-establishable ────────────
    # One Redis outage used to kill the consumer thread forever: consume
    # raised straight through run_forever's bare loop, nothing ever
    # restarted it, and the queue went unserved until process restart.
    # The broker can now re-establish its own socket and the worker
    # exposes the recovery primitives so the loop can survive.
    var dying = TaskBroker.connect(host, port, reliable=False)
    _ = dying.enqueue(queue, _payload())
    var dying_worker = QueueWorker(dying^, "reconnect")
    _assert(
        dying_worker.process_once(queue, _ok_handler, timeout_sec=1),
        "reconnect: the first consume works",
    )
    dying_worker.close_broker()
    var probe2 = TaskBroker.connect(host, port, reliable=False)
    _ = probe2.enqueue(queue, _payload())
    dying_worker.reconnect_broker()
    _assert(
        dying_worker.process_once(queue, _ok_handler, timeout_sec=1),
        "reconnect: after reconnect the same worker consumes again",
    )
    probe2.close()

    plain.flush(queue)
    safe.flush_reliable(queue)
    print("")
    print("task broker reliable switch: all assertions passed")
