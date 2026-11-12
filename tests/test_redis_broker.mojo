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


def test_client_command_edges(host: String, port: Int) raises:
    """The data-command edges no broker exercise reaches on its own.

    The broker and history layers only ever issue the happy middle of
    the command set, so four edges have no direct witness: the ``EX``
    TTL must actually expire the key (dropping it leaves an immortal
    key behind), ``BRPOP`` must return the *value* slot of the reply
    tuple, not the key slot, ``eval_int`` must refuse a non-integer
    reply instead of handing back a garbage 0, and ``DEL`` of a missing
    key is ``False`` — nothing was removed.
    """
    var client = RedisClient.connect(host, port)
    _ = client.delete("rb:ttl")
    _ = client.delete("rb:list")

    # 1. TTL: the key must really expire.
    _assert(client.set("rb:ttl", "x", ttl_sec=1), "SET with EX -> True")
    _assert(client.exists("rb:ttl") == 1, "the key exists before expiry")
    _ = Python.import_module("time").sleep(1.4)
    _assert(
        client.exists("rb:ttl") == 0,
        "the TTL expired the key (an EX-less SET leaves it immortal)",
    )

    # 2. List order and the BRPOP reply tuple's value slot.
    _ = client.lpush("rb:list", "first")
    _ = client.lpush("rb:list", "second")
    var slice = client.lrange("rb:list", 0, -1)
    _assert(
        len(slice) == 2 and slice[0] == "second" and slice[1] == "first",
        "LPUSH prepends: lrange reads second, first",
    )
    _assert(
        client.brpop("rb:list").value() == "first",
        "BRPOP pops the rightmost *value*, not the key slot",
    )
    _assert(client.llen("rb:list") == 1, "llen drops to 1 after the pop")
    _assert(
        client.lrem("rb:list", 0, "second") == 1,
        "lrem reports what it removed",
    )
    _ = client.delete("rb:list")

    # 3. eval_int refuses a non-integer reply.
    var keys = List[String]()
    var args = List[String]()
    _assert(
        client.eval_int("return 42", keys^, args^) == 42,
        "eval_int returns the script's integer",
    )
    var refused = ""
    try:
        _ = client.eval_int('return "x"', keys^, args^)
    except e:
        refused = String(e)
    _assert(
        "non-integer" in refused,
        "eval_int refuses a string reply by name: " + refused,
    )

    # 4. eval_optional_text: nil scripts give None, not "".
    var none_result = client.eval_optional_text("return false", keys^, args^)
    _assert(none_result is None, "a nil script reply is None")
    var text_result = client.eval_optional_text("return 'hi'", keys^, args^)
    _assert(
        text_result is not None and text_result.value() == "hi",
        "a text script reply comes back verbatim",
    )

    # 5. DEL of a missing key is False.
    _assert(
        not client.delete("rb:never-existed"),
        "DEL of a missing key reports False",
    )

    client.close()


def test_broker_dlq_peek_flush_and_limit_edges(host: String, port: Int) raises:
    """Peek bounds, the shared-DLQ covenant, reclaim limits, error chains.

    ``peek_dlq(queue, n)`` returns *at most n* envelopes — the DLQ is
    evidence, and a slice drifting by one leaks or hides entries; one
    stranded task cannot tell ``count-1`` from ``count``, so two are
    needed.  ``flush_reliable`` deliberately leaves ``<queue>:dlq``
    alone: the DLQ is shared with the plain path, and deleting it here
    would quietly discard plain-path evidence (use ``flush()`` for
    that).  ``reclaim_expired(queue, 0)`` is a documented no-op — limit
    zero must reclaim nothing, not everything in flight.  And repeated
    failures chain their errors with ``" | "`` — dropping the separator
    makes the two reasons one unparseable blob.
    """
    var broker = TaskBroker.connect(host, port, reliable=False)
    var queue = "test:broker-edges"
    broker.flush(queue)
    _ = broker.enqueue(queue, {"n": 1}, max_attempts=1)
    _ = broker.enqueue(queue, {"n": 2}, max_attempts=1)
    var m1 = broker.consume(queue, timeout_sec=1)
    var m2 = broker.consume(queue, timeout_sec=1)
    _assert(m1 is not None and m2 is not None, "both tasks consumed")
    _ = broker.retry_or_dlq(m1.value().copy(), "e1")
    _ = broker.retry_or_dlq(m2.value().copy(), "e2")
    _assert(broker.dlq_size(queue) == 2, "both dead-lettered")

    var one = broker.peek_dlq(queue, 1)
    _assert(
        len(one) == 1, "peek_dlq(queue, 1) returns exactly 1 envelope"
    )
    _assert(
        len(broker.peek_dlq(queue, 5)) == 2, "peek_dlq never returns past 5"
    )
    broker.flush(queue)
    broker.close()

    # flush_reliable must leave the shared DLQ alone.
    var safe = TaskBroker.connect(host, port, reliable=True)
    _ = safe.enqueue(queue, {"n": 3}, max_attempts=3)
    var reserved = safe.consume(queue, timeout_sec=1)
    _assert(reserved is not None, "the covenant task is reserved")
    var first = reserved.value().copy()
    _assert(
        not safe.retry_or_dlq(first, "first"),
        "a retryable failure goes back to ready, not the DLQ",
    )
    var second = safe.consume(queue, timeout_sec=1)
    _assert(second is not None, "the retried task is reserved again")
    _assert(
        safe.retry_or_dlq(second.value().copy(), "second"),
        "attempts exhausted: it dead-letters",
    )
    _assert(safe.dlq_size(queue) == 1, "the DLQ holds the covenant task")
    var dlq_body = safe.peek_dlq(queue, 1)
    _assert(
        dlq_body[0].find("first | second") >= 0,
        "chained failures are joined with ' | ', got " + dlq_body[0],
    )
    safe.flush_reliable(queue)
    _assert(
        safe.dlq_size(queue) == 1,
        "flush_reliable spares the shared DLQ (use flush() for that)",
    )

    # A zero limit reclaims nothing, even past the visibility deadline.
    _ = safe.enqueue(queue, {"n": 4}, max_attempts=1)
    var taken = safe.consume(queue, timeout_sec=1, visibility_timeout_sec=1)
    _assert(taken is not None, "reserved for the limit test")
    _ = Python.import_module("time").sleep(1.2)
    _assert(
        safe.reclaim_expired(queue, 0) == 0,
        "limit 0 reclaims nothing",
    )
    _assert(
        safe.inflight(queue) == 1,
        "the zero-limit reclaim leaves the task in flight",
    )
    _assert(
        safe.reclaim_expired(queue, 10) == 1,
        "a real limit reclaims the expired lease",
    )
    safe.flush(queue)
    safe.close()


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

    # 1b. command edges the broker never reaches
    test_client_command_edges(host, port)

    # 1c. DLQ peek bounds, flush covenant, reclaim limit, error chains
    test_broker_dlq_peek_flush_and_limit_edges(host, port)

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
