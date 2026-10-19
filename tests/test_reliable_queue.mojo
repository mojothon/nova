"""Reliable task queue (reserve → ack) integration test — V2-17 additive half.

Requires a running ``redis-server`` (started by ``tests/run_tests.sh``
section 66c on port 6399; override with ``NOVA_REDIS_PORT``).

This pins the property ``TaskBroker.consume`` cannot provide: a task that
has been taken by a worker which then dies is not lost.  It is a separate
API (``enqueue_reliable`` / ``reserve`` / ``ack``); ``consume`` keeps its
pop-and-forget semantics, which is why tests/test_known_gaps.mojo keeps
its V2-17 tripwire.

Assertions:
1. enqueue_reliable → pending_reliable == 1; the plain queue stays empty
2. reserve → task moves to in-flight, becomes invisible to a second worker
3. ack → leaves the flight list and cannot be reserved again
4. reserved + never acked + visibility timeout expired → reclaim_expired
   makes it visible again (same id) — the crash case
5. reclaim before the deadline is a no-op (no premature redelivery)
6. a lease lost between BRPOPLPUSH and the lease write is also recovered
   (otherwise that id stalls in flight forever)
7. ReliableQueueWorker.process_once acks on success; a failing handler
   bumps attempts and lands on the DLQ once they are exhausted
8. flush_reliable clears the reliable keys but leaves the shared DLQ alone
"""

from std.python import Python, PythonObject

from nova.tasks import TaskBroker, TaskMessage, ReliableQueueWorker
from nova.tasks.redis_client import RedisClient


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("Nova reliable queue test FAILED: " + msg)
    print("  ok:", msg)


def _redis_port() raises -> Int:
    var getenv = Python.evaluate(
        "lambda k, d: __import__('os').environ.get(k, d)"
    )
    return Int(py=getenv("NOVA_REDIS_PORT", "6399"))


def _sleep(sec: Float64) raises:
    _ = Python.import_module("time").sleep(sec)


def _dict() raises -> PythonObject:
    return Python.evaluate("lambda: dict()")()


# ── handlers ──────────────────────────────────────────────────────────────


def _ok_handler(msg: TaskMessage) raises -> Bool:
    return True


def _fail_handler(msg: TaskMessage) raises -> Bool:
    return False


def main() raises:
    var host = "127.0.0.1"
    var port = _redis_port()
    var queue = "test:reliable"

    var broker = TaskBroker.connect(host, port, reliable=False)
    _assert(broker.ping(), "TaskBroker.ping() -> True")
    broker.flush(queue)
    broker.flush_reliable(queue)

    # 1. enqueue into the reliable side only
    var payload = _dict()
    payload["type"] = "email"
    payload["to"] = "a@b.c"
    var task_id = broker.enqueue_reliable(queue, payload, max_attempts=2)
    _assert(task_id.byte_length() > 0, "enqueue_reliable returns a task id")
    _assert(broker.pending_reliable(queue) == 1, "pending_reliable() == 1")
    _assert(
        broker.pending(queue) == 0, "plain queue is untouched (separate keys)"
    )
    _assert(broker.inflight(queue) == 0, "nothing in flight yet")

    # 2. reserve moves it aside instead of deleting it
    var m1 = broker.reserve(queue, timeout_sec=2, visibility_timeout_sec=30)
    _assert(m1 is not None, "reserve() returns a task")
    var msg1 = m1.value().copy()
    _assert(msg1.id == task_id, "reserved message carries the enqueued id")
    _assert(msg1.attempts == 1, "reserved message starts at attempts == 1")
    _assert(
        msg1.payload.find("email") >= 0,
        "envelope body survives the round-trip through <queue>:r:msg",
    )
    _assert(
        broker.inflight(queue) == 1, "inflight() == 1 while the handler runs"
    )
    _assert(
        broker.pending_reliable(queue) == 0, "reserved task left the ready list"
    )
    _assert(
        broker.reserve(queue, timeout_sec=1) is None,
        "a second worker cannot see the reserved task",
    )

    # 3. ack removes it for good
    _assert(broker.ack(msg1), "ack() -> True")
    _assert(broker.inflight(queue) == 0, "inflight() == 0 after ack")
    _assert(
        broker.reserve(queue, timeout_sec=1) is None,
        "acked task is not redelivered",
    )

    # 4. the crash case: reserved, never acked, lease expires
    _ = broker.enqueue_reliable(queue, {"n": 1}, max_attempts=2)
    var r1 = broker.reserve(queue, timeout_sec=2, visibility_timeout_sec=1)
    _assert(r1 is not None, "task reserved for the crash case")
    var lost = r1.value().copy()
    _assert(
        broker.reclaim_expired(queue) == 0,
        "not reclaimable while the lease is still valid",
    )
    _sleep(1.6)
    _assert(
        broker.reclaim_expired(queue) == 1,
        "reclaim_expired() picks the task back up once its lease expires",
    )
    _assert(
        broker.pending_reliable(queue) == 1, "recovered task is visible again"
    )
    var r2 = broker.reserve(queue, timeout_sec=2, visibility_timeout_sec=30)
    _assert(r2 is not None, "recovered task can be reserved")
    _assert(
        r2.value().id == lost.id,
        "redelivery is the same task, not a lost one",
    )
    _assert(broker.ack(r2.value()), "ack() works on a redelivered task")

    # 5. Upgrade/repair case: an inflight id from an older worker may lack
    #    a lease. The current atomic reserve cannot create this state.
    _ = broker.enqueue_reliable(queue, {"n": 2}, max_attempts=2)
    var r3 = broker.reserve(queue, timeout_sec=2, visibility_timeout_sec=300)
    _assert(r3 is not None, "task reserved for the missing-lease case")
    var orphaned = r3.value().copy()
    var raw = RedisClient.connect(host, port)
    _ = raw.hdel(queue + ":r:lease", orphaned.id)
    raw.close()
    _assert(broker.inflight(queue) == 1, "orphaned id is still in flight")
    _assert(
        broker.reclaim_expired(queue) == 1,
        "an id with no lease is treated as recoverable",
    )
    _assert(
        broker.ack(orphaned) == False,
        "ack() reports False for a task no longer in flight",
    )
    _assert(
        broker.pending_reliable(queue) == 1,
        "a stale ack leaves the reclaimed task ready",
    )
    var recovered = broker.reserve(
        queue, timeout_sec=2, visibility_timeout_sec=30
    )
    _assert(recovered is not None, "stale ack does not delete the task body")
    _assert(
        recovered.value().id == orphaned.id, "recovered body keeps the task id"
    )
    _assert(
        broker.ack(orphaned) == False,
        "an old delivery cannot acknowledge a new reservation",
    )
    _assert(broker.inflight(queue) == 1, "new reservation remains in flight")
    _assert(
        broker.ack(recovered.value()), "the current delivery can acknowledge"
    )

    _ = broker.enqueue_reliable(queue, {"n": 21}, max_attempts=2)
    var stale_failure = broker.reserve(
        queue, timeout_sec=2, visibility_timeout_sec=300
    )
    _assert(
        stale_failure is not None, "task reserved for stale failure fencing"
    )
    var old_delivery = stale_failure.value().copy()
    var raw_failure = RedisClient.connect(host, port)
    _ = raw_failure.hdel(queue + ":r:lease", old_delivery.id)
    raw_failure.close()
    _assert(
        broker.reclaim_expired(queue) == 1, "failed delivery can be reclaimed"
    )
    var current_delivery = broker.reserve(
        queue, timeout_sec=2, visibility_timeout_sec=30
    )
    _assert(current_delivery is not None, "reclaimed failure can be reserved")
    _ = broker.fail_reliable(old_delivery, "late failure")
    _assert(
        broker.inflight(queue) == 1,
        "an old failure cannot move the current reservation",
    )
    _assert(
        broker.pending_reliable(queue) == 0,
        "an old failure cannot create a duplicate retry",
    )
    _assert(
        broker.ack(current_delivery.value()),
        "current delivery survives the stale failure",
    )
    broker.flush_reliable(queue)

    # 6/7. the reliable worker acks on success and dead-letters on failure
    var worker_broker = TaskBroker.connect(host, port, reliable=False)
    var worker = ReliableQueueWorker(worker_broker^)
    _ = broker.enqueue_reliable(queue, {"n": 3}, max_attempts=2)
    _assert(
        worker.process_once(queue, _ok_handler), "worker processed one task"
    )
    _assert(
        broker.inflight(queue) == 0, "successful handler acked automatically"
    )
    _assert(broker.pending_reliable(queue) == 0, "nothing left queued")

    # max_attempts=3 here so the retry axis is exercised before the DLQ one.
    # attempts starts at 1 and counts every delivery, so this task is served
    # twice: attempt 2 goes back to ready, attempt 3 lands on the DLQ — the
    # same accounting retry_or_dlq uses on the plain path.
    _ = broker.enqueue_reliable(queue, {"n": 4}, max_attempts=3)
    _assert(
        worker.process_once(queue, _fail_handler), "failing handler processed"
    )
    _assert(
        broker.pending_reliable(queue) == 1, "failed task went back to ready"
    )
    _assert(broker.inflight(queue) == 0, "failed task is not left in flight")
    var retried = broker.reserve(
        queue, timeout_sec=2, visibility_timeout_sec=30
    )
    _assert(retried is not None, "retry is reservable")
    _assert(retried.value().attempts == 2, "attempts bumped to 2")
    _assert(
        retried.value().last_error != "", "error text recorded on the envelope"
    )
    _assert(
        broker.fail_reliable(retried.value(), "second failure"),
        "fail_reliable reports True once attempts are exhausted",
    )
    _assert(
        broker.dlq_size(queue) == 1, "attempts exhausted → dead-letter queue"
    )
    _assert(
        worker.process_once(queue, _fail_handler, timeout_sec=1) == False,
        "queue is drained after the DLQ move",
    )
    _assert(
        broker.pending_reliable(queue) == 0, "DLQed task left the ready list"
    )
    _assert(broker.inflight(queue) == 0, "DLQed task left the flight list")

    # 8. flush_reliable does not eat the shared dead-letter queue
    broker.flush_reliable(queue)
    _assert(broker.pending_reliable(queue) == 0, "flush_reliable clears ready")
    _assert(broker.inflight(queue) == 0, "flush_reliable clears in-flight")
    _assert(
        broker.dlq_size(queue) == 1,
        "flush_reliable leaves the shared DLQ alone",
    )
    broker.flush(queue)
    _assert(broker.dlq_size(queue) == 0, "flush() clears the DLQ")
    broker.close()

    print("可靠队列(reserve → ack)集成测试全部通过")
