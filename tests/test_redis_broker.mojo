"""Redis task-queue broker integration test (PLAN.md P2 — Redis broker + DLQ).

Requires a running ``redis-server`` (started by ``tests/run_tests.sh``
section 66 on port 6399; override with ``NOVA_REDIS_PORT``).

Assertions:
1. PING round-trip → True
2. SET/GET round-trip → stored value matches
3. enqueue → pending() == 1
4. consume() → payload/attempts/max_attempts/id populated
5. FIFO order: two messages consumed in insertion order
6. handler success path via QueueWorker.process_once → acknowledged
7. handler failure retried (attempts bumped), then lands on DLQ at
   max_attempts, with error history preserved
8. BRPOP on an empty queue times out → None
9. flush() clears the queue and the DLQ
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.tasks.redis_client import RedisClient
from nova.tasks.broker import TaskBroker, TaskMessage, QueueWorker


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("Nova Redis broker test FAILED: " + msg)
    print("  ok:", msg)


def _redis_port() raises -> Int:
    var getenv = Python.evaluate("lambda k, d: __import__('os').environ.get(k, d)")
    return Int(py=getenv("NOVA_REDIS_PORT", "6399"))


def _dict() raises -> PythonObject:
    return Python.evaluate("lambda: dict()")()


def _payload_obj() raises -> PythonObject:
    var p = _dict()
    p["type"] = "email"
    p["to"] = "a@b.c"
    return p


# ── handlers ──────────────────────────────────────────────────────────────

def _ok_handler(msg: TaskMessage) raises -> Bool:
    return True


def _fail_handler(msg: TaskMessage) raises -> Bool:
    return False


def main() raises:
    var host = "127.0.0.1"
    var port = _redis_port()
    var queue = "test:jobs"

    # 1. PING + basic string ops through the raw client
    var client = RedisClient.connect(host, port)
    _assert(client.ping(), "RedisClient.ping() -> True")
    _assert(client.set("k1", "v1"), "SET k1 v1 -> True")
    var got = client.get("k1")
    _assert(
        got is not None and got.value() == "v1",
        "GET k1 -> 'v1' (got '" + (got.value() if got is not None else "<none>") + "')",
    )
    _assert(client.delete("k1"), "DEL k1 -> True")
    client.close()

    # 2. Broker: enqueue + pending
    var broker = TaskBroker.connect(host, port, reliable=False)
    _assert(broker.ping(), "TaskBroker.ping() -> True")
    broker.flush(queue)
    var task_id = broker.enqueue(queue, _payload_obj(), max_attempts=2)
    _assert(task_id.byte_length() > 0, "enqueue returns non-empty id")
    _assert(broker.pending(queue) == 1, "pending() == 1 after enqueue")

    # 3. consume
    var m1 = broker.consume(queue, timeout_sec=2)
    _assert(m1 is not None, "consume() returns a message")
    var msg1 = m1.value().copy()
    _assert(msg1.id == task_id, "message id matches enqueue id")
    _assert(msg1.attempts == 1, "message starts at attempts == 1")
    _assert(msg1.max_attempts == 2, "message carries max_attempts == 2")
    _assert(
        msg1.payload.find('"type"') >= 0 and msg1.payload.find("email") >= 0,
        "payload JSON text round-trips (contains type/email)",
    )
    _assert(broker.pending(queue) == 0, "pending() == 0 after consume")

    # 4. FIFO order across two messages
    _ = broker.enqueue(queue, {"n": 1}, max_attempts=2)
    _ = broker.enqueue(queue, {"n": 2}, max_attempts=2)
    var a = broker.consume(queue, timeout_sec=2)
    var b = broker.consume(queue, timeout_sec=2)
    _assert(a is not None and b is not None, "two messages consumed")
    _assert(
        a.value().payload.find('"n": 1') >= 0 and b.value().payload.find('"n": 2') >= 0,
        "FIFO: first-in first-out order preserved",
    )

    # 5. Worker success path (worker owns its own broker connection)
    var worker_broker = TaskBroker.connect(host, port, reliable=False)
    var worker = QueueWorker(worker_broker^)
    _ = broker.enqueue(queue, {"n": 3}, max_attempts=2)
    var processed = worker.process_once(queue, _ok_handler, timeout_sec=2)
    _assert(processed, "QueueWorker.process_once consumed a message")
    _assert(broker.pending(queue) == 0, "queue drained after success (no retry)")

    # 6. Failure → retry with bumped attempts → DLQ at max_attempts
    var err1 = broker.enqueue(queue, {"n": 4}, max_attempts=3)
    _ = worker.process_once(queue, _fail_handler, timeout_sec=2)
    _assert(broker.pending(queue) == 1, "failed message re-queued (attempt 2/3)")
    var m2 = broker.consume(queue, timeout_sec=2)
    _assert(m2 is not None, "retried message consumed")
    _assert(m2.value().attempts == 2, "attempts bumped to 2 on retry")
    _assert(
        m2.value().last_error.find("handler returned False") >= 0,
        "last_error records the failure reason",
    )
    _ = broker.retry_or_dlq(m2.value().copy(), "handler returned False")
    _assert(
        broker.pending(queue) == 0 and broker.dlq_size(queue) == 1,
        "message moved to DLQ once max_attempts reached",
    )
    var dlq_peek = broker.peek_dlq(queue, 5)
    _assert(len(dlq_peek) == 1, "DLQ peek returns 1 envelope")
    _assert(
        dlq_peek[0].find(err1) >= 0, "DLQ envelope preserves the original task id"
    )

    # 7. BRPOP timeout on empty queue
    var none_msg = broker.consume(queue, timeout_sec=1)
    _assert(none_msg is None, "consume() on empty queue times out -> None")

    # 8. flush
    broker.flush(queue)
    _assert(
        broker.pending(queue) == 0 and broker.dlq_size(queue) == 0,
        "flush() clears queue and DLQ",
    )

    broker.close()
    print("Nova Redis broker test PASSED.")
