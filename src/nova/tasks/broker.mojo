"""Redis-backed distributed task queue with a dead-letter queue.

``TaskBroker`` is a durable, cross-process work queue built on Redis lists:
producers ``enqueue`` JSON envelopes (id, payload, attempts, max_attempts,
created_at, last_error), and any number of workers ``consume`` via blocking
``BRPOP`` so a single queue can be drained by multiple Nova processes /
workers at once.  When a handler fails, the envelope is re-queued with
``attempts + 1``; once ``attempts >= max_attempts`` it is moved to the
``<queue>:dlq`` dead-letter queue instead of being lost.

Quick start::

    from nova.tasks.broker import TaskBroker, QueueWorker

    var broker = TaskBroker.connect("127.0.0.1", 6379)

    # Producer
    var task_id = broker.enqueue("jobs", {"type": "email", "to": "a@b.c"})

    # Consumer — run a handler loop in any worker process
    var worker = QueueWorker(broker)
    worker.run_forever("jobs", handle_job)   # blocks; handles retries + DLQ

``handle_job`` has the signature ``fn(TaskMessage) raises -> Bool``; return
True on success, False (or raise) on failure to trigger a retry.
"""

from std.collections import List
from std.python import Python, PythonObject
from std.atomic import Atomic, Ordering

from nova.tasks.types import TaskMessage
from nova.tasks.redis_client import RedisClient
from nova.tasks.history import TaskHistory


# ── Broker ────────────────────────────────────────────────────────────────

struct TaskBroker(Movable):
    """A Redis-backed durable queue + dead-letter queue.

    The envelope is JSON produced/consumed through Python's ``json`` module
    (matching the rest of ``nova.tasks``), while all Redis traffic flows
    through the pure-Mojo :class:`RedisClient`.
    """

    var _client: RedisClient
    var _json: PythonObject
    var _uuid: PythonObject
    var _datetime: PythonObject

    def __init__(out self) raises:
        self._client = RedisClient()
        self._json = Python.evaluate("lambda: None")()
        self._uuid = Python.evaluate("lambda: None")()
        self._datetime = Python.evaluate("lambda: None")()

    def __init__(out self, *, deinit move: Self):
        self._client = move._client^
        self._json = move._json
        self._uuid = move._uuid
        self._datetime = move._datetime

    @staticmethod
    def connect(host: String = "127.0.0.1", port: Int = 6379) raises -> Self:
        """Connect to a Redis server and prepare the broker."""
        var b = Self()
        b._client = RedisClient.connect(host, port)
        b._json = Python.import_module("json")
        b._uuid = Python.import_module("uuid")
        b._datetime = Python.import_module("datetime")
        return b^

    def close(mut self):
        """Close the underlying Redis connection.

        Covenant: idempotent and never raises (delegates to
        :class:`RedisClient.close`, which has the same contract).
        Ownership: the broker owns its ``RedisClient`` exclusively
        (``Movable``); call ``close()`` explicitly — see
        :class:`RedisClient` for the move-semantics rationale.
        """
        self._client.close()

    def ping(self) raises -> Bool:
        """Round-trip health check."""
        return self._client.ping()

    # ── envelope helpers ─────────────────────────────────────────────────

    def _dlq_key(self, queue: String) -> String:
        return queue + ":dlq"

    def _now_iso(self) raises -> String:
        var now = self._datetime.datetime.now(self._datetime.timezone.utc)
        return String(now.isoformat())

    def _envelope_to_text(self, env: PythonObject) raises -> String:
        return String(self._json.dumps(env))

    def _build_envelope(
        self,
        queue: String,
        payload: PythonObject,
        max_attempts: Int,
        attempts: Int,
        msg_id: String,
        created_at: String,
        last_error: String,
    ) raises -> PythonObject:
        var env = Python.evaluate("lambda: dict()")()
        env["id"] = PythonObject(msg_id)
        env["queue"] = PythonObject(queue)
        env["payload"] = payload
        env["attempts"] = PythonObject(attempts)
        env["max_attempts"] = PythonObject(max_attempts)
        env["created_at"] = PythonObject(created_at)
        if last_error == "":
            env["last_error"] = Python.evaluate("lambda: None")()
        else:
            env["last_error"] = PythonObject(last_error)
        return env

    def _parse_envelope(self, body: String, queue: String) raises -> TaskMessage:
        var obj = self._json.loads(PythonObject(body))
        var msg_id = String(obj["id"])
        var payload = String(self._json.dumps(obj["payload"]))
        var attempts = Int(py=obj["attempts"])
        var max_attempts = Int(py=obj["max_attempts"])
        var created_at = String(obj["created_at"])
        var last_error = String()
        var _is_none = Python.evaluate("lambda v: v is None")
        if not Bool(_is_none(obj["last_error"])):
            last_error = String(obj["last_error"])
        return TaskMessage(
            msg_id, queue, payload, attempts, max_attempts, created_at, last_error
        )

    # ── producer API ─────────────────────────────────────────────────────

    def enqueue(
        self,
        queue: String,
        payload: PythonObject,
        max_attempts: Int = 3,
    ) raises -> String:
        """Push a task onto ``queue``; returns the generated task id."""
        var msg_id = String(self._uuid.uuid4())
        var created_at = self._now_iso()
        var env = self._build_envelope(
            queue, payload, max_attempts, 1, msg_id, created_at, ""
        )
        var body = self._envelope_to_text(env)
        _ = self._client.lpush(queue, body)
        return msg_id

    # ── consumer API ─────────────────────────────────────────────────────

    def consume(self, queue: String, timeout_sec: Int = 5) raises -> Optional[TaskMessage]:
        """Block up to ``timeout_sec`` for the next task (None on timeout).

        ``BRPOP`` guarantees that concurrent consumers each receive
        distinct messages, enabling horizontal fan-out across workers.
        """
        var raw = self._client.brpop(queue, timeout_sec)
        if raw is None:
            return None
        return self._parse_envelope(raw.value(), queue)

    def retry_or_dlq(self, msg: TaskMessage, error: String) raises -> Bool:
        """Re-queue a failed message, or move it to the dead-letter queue.

        Increments ``attempts``; when the new attempt count reaches
        ``max_attempts`` the envelope is pushed onto ``<queue>:dlq`` and
        True is returned.  Otherwise it is pushed back onto the live queue
        and False is returned.
        """
        var new_attempts = msg.attempts + 1
        var last_error = msg.last_error
        if last_error != "":
            last_error += " | "
        last_error += error
        var env = self._build_envelope(
            msg.queue,
            self._json.loads(PythonObject(msg.payload)),
            msg.max_attempts,
            new_attempts,
            msg.id,
            msg.created_at,
            last_error,
        )
        var body = self._envelope_to_text(env)
        if new_attempts >= msg.max_attempts:
            _ = self._client.lpush(self._dlq_key(msg.queue), body)
            return True
        _ = self._client.lpush(msg.queue, body)
        return False

    # ── observability / maintenance ──────────────────────────────────────

    def pending(self, queue: String) raises -> Int:
        """Number of tasks waiting on the live queue."""
        return self._client.llen(queue)

    def dlq_size(self, queue: String) raises -> Int:
        """Number of tasks stranded on the dead-letter queue."""
        return self._client.llen(self._dlq_key(queue))

    def peek_dlq(self, queue: String, count: Int = 10) raises -> List[String]:
        """Return up to ``count`` raw envelopes from the dead-letter queue."""
        return self._client.lrange(self._dlq_key(queue), 0, count - 1)

    def flush(self, queue: String) raises:
        """Delete the queue and its dead-letter queue (all tasks dropped)."""
        _ = self._client.delete(queue)
        _ = self._client.delete(self._dlq_key(queue))


# ── Worker ────────────────────────────────────────────────────────────────

struct QueueWorker(Movable):
    """Consumes one queue through a handler loop with retry/DLQ semantics.

    The handler is a plain function ``fn(TaskMessage) raises -> Bool``.
    Return True to acknowledge the task, False or raise to schedule a retry
    (envelope is re-queued; it lands on the DLQ once ``max_attempts`` is
    reached).  Run the loop synchronously with :meth:`run_forever`, or poll
    with :meth:`process_once`.

    When a ``history`` (:class:`nova.tasks.history.TaskHistory`) is given,
    every handled message is recorded automatically: ``running`` when it is
    consumed, then ``succeeded`` or ``failed`` (with the error text) once
    the handler returns.  ``worker_name`` labels those records.
    """

    var _broker: TaskBroker
    var _worker_name: String
    var _history: Optional[TaskHistory]

    def __init__(
        out self,
        var broker: TaskBroker,
        var worker_name: String = "",
        var history: Optional[TaskHistory] = None,
    ):
        self._broker = broker^
        self._worker_name = worker_name^
        self._history = history^

    def process_once(
        self,
        queue: String,
        handler: def(TaskMessage) raises thin -> Bool,
        timeout_sec: Int = 1,
    ) raises -> Bool:
        """Consume at most one message and run the handler.

        Returns True when a message was processed (success or failure — in
        the latter case it was retried/DLQed already), False on timeout.
        """
        var msg = self._broker.consume(queue, timeout_sec)
        if msg is None:
            return False
        self._handle(msg.value(), handler)
        return True

    def run_forever(
        self,
        queue: String,
        handler: def(TaskMessage) raises thin -> Bool,
        timeout_sec: Int = 1,
        stop: Optional[Pointer[Atomic[DType.uint8], MutUntrackedOrigin]] = None,
    ) raises:
        """Consume ``queue`` forever until the stop flag is raised.

        Each message is processed and retried/DLQed by the broker.  The
        optional ``stop`` flag is a heap-allocated atomic cell; callers can
        set it from another thread (or signal handler) to break the loop.
        """
        while True:
            if stop is not None and Bool(
                stop.value()[].load[ordering=Ordering.ACQUIRE]()
            ):
                break
            var msg = self._broker.consume(queue, timeout_sec)
            if msg is None:
                continue
            self._handle(msg.value(), handler)

    def _handle(
        self,
        msg: TaskMessage,
        handler: def(TaskMessage) raises thin -> Bool,
    ) raises:
        if self._history is not None:
            _ = self._history.value().record_started(msg, self._worker_name)
        var ok = False
        var err = String()
        try:
            ok = handler(msg)
        except e:
            err = String(e)
        if ok:
            if self._history is not None:
                _ = self._history.value().record_succeeded(msg, self._worker_name)
            return  # acknowledged — already popped from the queue by BRPOP
        if err == "":
            err = "handler returned False"
        if self._history is not None:
            _ = self._history.value().record_failed(msg, self._worker_name, err)
        _ = self._broker.retry_or_dlq(msg, err)
