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

Two consumption paths, deliberately separate::

    broker.enqueue / broker.consume          # pop-and-forget (BRPOP)
    broker.enqueue_reliable / reserve / ack  # reserve → ack

The first is what ``QueueWorker`` used to drive: fast, but the moment
BRPOP returns, the task is gone from Redis — a worker killed
mid-handler takes its task with it.  The second (added for roadmap
V2-17) keeps the task on the server until it is acked, and returns it to
the queue when its visibility timeout expires, so a killed worker costs
latency instead of work.

Since 4.0.0 the plain API is served by the **second** path: ``reliable``
defaults to ``True``, so a new broker reserves rather than pops. The
change is exactly as wide as its subject — a task that used to vanish on
a killed worker now comes back, which is why it waited for a MAJOR.
Pass ``reliable=False`` for the old pop-and-forget behaviour. The two key
spaces never alias, so entries written by one path are simply not seen
by the other's counters.
"""

from std.collections import List
from std.python import Python, PythonObject
from std.atomic import Atomic, Ordering

from nova.tasks.types import TaskMessage
from nova.tasks.redis_client import RedisClient
from nova.tasks.history import TaskHistory
from nova.core.uuid import uuid_v4
from nova.core.datetime import now_utc_isoformat


# ── Broker ────────────────────────────────────────────────────────────────


struct TaskBroker(Movable):
    """A Redis-backed durable queue + dead-letter queue.

    The envelope is JSON produced/consumed through Python's ``json`` module
    (matching the rest of ``nova.tasks``), while all Redis traffic flows
    through the pure-Mojo :class:`RedisClient`.
    """

    var _client: RedisClient
    var _json: PythonObject
    var _reliable: Bool
    var _host: String
    var _port: Int

    def __init__(out self, reliable: Bool = True) raises:
        """Build a broker; *reliable* picks which queue the plain API uses.

        ``True`` (the default since 4.0.0) routes the plain methods onto
        the reserve/ack path: a task stays on the server until it is
        acked, and comes back when its lease expires. ``False`` keeps the
        pre-4.0 behaviour — ``BRPOP``, pop-and-forget. See
        :meth:`is_reliable`.
        """
        self._client = RedisClient()
        self._json = PythonObject(None)
        self._reliable = reliable
        self._host = "127.0.0.1"
        self._port = 6379

    def __init__(out self, *, deinit move: Self):
        self._client = move._client^
        self._json = move._json
        self._reliable = move._reliable
        self._host = move._host
        self._port = move._port

    @staticmethod
    def connect(
        host: String = "127.0.0.1",
        port: Int = 6379,
        reliable: Bool = True,
    ) raises -> Self:
        """Connect to a Redis server and prepare the broker.

        *reliable* defaults to ``True`` (4.0.0): 3.2.0 added the ability
        to choose per broker, and flipping the default is the behaviour
        change V2-17 reserved for a MAJOR — a task that used to vanish
        on a killed worker now comes back. Pass ``False`` for the old
        pop-and-forget path.
        """
        var b = Self(reliable)
        b._client = RedisClient.connect(host, port)
        b._json = Python.import_module("json")
        b._host = host
        b._port = port
        return b^

    def is_reliable(self) -> Bool:
        """Whether the plain API is served by the reserve/ack path."""
        return self._reliable

    def reconnect(mut self) raises:
        """Re-establish the Redis connection after a fatal socket error.

        ``consume`` raising "redis: connection unavailable" is
        recoverable — the socket is closed (or about to be), so opening
        a fresh one against the remembered host/port restores the
        broker. Before this existed, one outage permanently killed any
        consumer loop built on this broker.
        """
        self._client.close()
        self._client = RedisClient.connect(self._host, self._port)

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

    # Reliable-queue keys (V2-17).  Deliberately a separate key space from
    # the plain queue: the plain one stores JSON bodies on ``<queue>`` and
    # the reliable one stores *ids* on ``<queue>:r`` with bodies beside
    # them, so neither can alias the other's entries.
    def _r_ready_key(self, queue: String) -> String:
        return queue + ":r"

    def _r_inflight_key(self, queue: String) -> String:
        return queue + ":r:inflight"

    def _r_msgs_key(self, queue: String) -> String:
        return queue + ":r:msg"

    def _r_lease_key(self, queue: String) -> String:
        return queue + ":r:lease"

    def _r_delivery_key(self, queue: String) -> String:
        return queue + ":r:delivery"

    def _now_epoch(self) raises -> Int:
        """Whole seconds since the Unix epoch (visibility deadlines use it)."""
        var time_mod = Python.import_module("time")
        return Int(py=time_mod.time())

    def _now_iso(self) raises -> String:
        return now_utc_isoformat()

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
        var env = Python.dict()
        env["id"] = PythonObject(msg_id)
        env["queue"] = PythonObject(queue)
        env["payload"] = payload
        env["attempts"] = PythonObject(attempts)
        env["max_attempts"] = PythonObject(max_attempts)
        env["created_at"] = PythonObject(created_at)
        if last_error == "":
            env["last_error"] = PythonObject(None)
        else:
            env["last_error"] = PythonObject(last_error)
        return env

    def _parse_envelope(
        self,
        body: String,
        queue: String,
        delivery_token: String = "",
    ) raises -> TaskMessage:
        var obj = self._json.loads(PythonObject(body))
        var msg_id = String(obj["id"])
        var payload = String(self._json.dumps(obj["payload"]))
        var attempts = Int(py=obj["attempts"])
        var max_attempts = Int(py=obj["max_attempts"])
        var created_at = String(obj["created_at"])
        var last_error = String()
        var b = Python.import_module("builtins")
        var is_none = b.id(obj["last_error"]) == b.id(Python.none())
        if not Bool(is_none):
            last_error = String(obj["last_error"])
        return TaskMessage(
            msg_id,
            queue,
            payload,
            attempts,
            max_attempts,
            created_at,
            last_error,
            delivery_token,
        )

    # ── producer API ─────────────────────────────────────────────────────

    def enqueue(
        self,
        queue: String,
        payload: PythonObject,
        max_attempts: Int = 3,
    ) raises -> String:
        """Push a task onto ``queue``; returns the generated task id.

        On a reliable broker this is :meth:`enqueue_reliable`: the body is
        stored and only its id becomes visible, which is what makes the
        task recoverable later.
        """
        if self._reliable:
            return self.enqueue_reliable(queue, payload, max_attempts)
        var msg_id = uuid_v4()
        var created_at = self._now_iso()
        var env = self._build_envelope(
            queue, payload, max_attempts, 1, msg_id, created_at, ""
        )
        var body = self._envelope_to_text(env)
        _ = self._client.lpush(queue, body)
        return msg_id

    # ── consumer API ─────────────────────────────────────────────────────

    def consume(
        self,
        queue: String,
        timeout_sec: Int = 5,
        visibility_timeout_sec: Int = 30,
    ) raises -> Optional[TaskMessage]:
        """Block up to ``timeout_sec`` for the next task (None on timeout).

        ``BRPOP`` guarantees that concurrent consumers each receive
        distinct messages, enabling horizontal fan-out across workers.

        On a reliable broker this is :meth:`reserve` instead: the task
        moves to the in-flight list and **stays there** until
        :meth:`ack`, so a worker killed mid-task costs one visibility
        timeout rather than the task. This is the default since 4.0.0;
        pass ``reliable=False`` for pop-and-forget semantics.
        """
        if self._reliable:
            return self.reserve(queue, timeout_sec, visibility_timeout_sec)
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

        On a reliable broker this is :meth:`fail_reliable`: same
        accounting, but the attempt is recorded against the stored body
        rather than by re-pushing the envelope.
        """
        if self._reliable:
            return self.fail_reliable(msg, error)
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
        """Number of tasks waiting on the live queue.

        Reliable brokers count the ready list, which excludes reserved
        tasks — the plain queue would report 0 the moment anything is
        taken, because taking it removed it.
        """
        if self._reliable:
            return self.pending_reliable(queue)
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
        if self._reliable:
            self.flush_reliable(queue)

    # ── reliable queue (V2-17) ───────────────────────────────────────────
    #
    # A parallel API beside enqueue/consume, used by the plain API by default
    # since 4.0.0. Pass reliable=False when pop-and-forget is intentional.
    #
    # These methods implement reserve → ack:
    #
    #   1. ``reserve`` atomically moves an id to ``<q>:r:inflight``, stamps
    #      its lease, and assigns a unique delivery token;
    #   2. the handler runs; ``ack`` removes the id only if its token still
    #      owns the current delivery;
    #   3. ``reclaim_expired`` atomically returns expired ids to ready and
    #      invalidates their delivery tokens.
    #
    # Bodies live in ``<q>:r:msg`` until atomically acked or dead-lettered.

    def enqueue_reliable(
        self,
        queue: String,
        payload: PythonObject,
        max_attempts: Int = 3,
    ) raises -> String:
        """Push a task onto the reliable ``queue``; returns the task id.

        Counterpart of :meth:`enqueue` for the reserve/ack side. The body
        and ready id are published by one Redis script, so a producer crash
        cannot leave an unreachable body between two commands.
        """
        var msg_id = uuid_v4()
        var env = self._build_envelope(
            queue, payload, max_attempts, 1, msg_id, self._now_iso(), ""
        )
        var body = self._envelope_to_text(env)
        var keys: List[String] = [
            self._r_msgs_key(queue), self._r_ready_key(queue),
        ]
        var arguments: List[String] = [msg_id, body]
        _ = self._client.eval_int(
            "redis.call('HSET', KEYS[1], ARGV[1], ARGV[2]); "
            "return redis.call('LPUSH', KEYS[2], ARGV[1])",
            keys,
            arguments,
        )
        return msg_id

    def reserve(
        self,
        queue: String,
        timeout_sec: Int = 5,
        visibility_timeout_sec: Int = 30,
    ) raises -> Optional[TaskMessage]:
        """Take the next task off ``queue`` *without* deleting it.

        The message moves to the in-flight list and becomes invisible to
        other workers for ``visibility_timeout_sec``.  Call :meth:`ack`
        once the work is done; if you never do, :meth:`reclaim_expired`
        makes it visible again after the timeout.  None on timeout.
        """
        if timeout_sec < 0:
            raise Error("reserve: timeout_sec must be non-negative")
        var time = Python.import_module("time")
        var stop_at = Float64(py=time.monotonic()) + Float64(timeout_sec)
        var delivery_token = uuid_v4()
        var keys: List[String] = [
            self._r_ready_key(queue),
            self._r_inflight_key(queue),
            self._r_msgs_key(queue),
            self._r_lease_key(queue),
            self._r_delivery_key(queue),
        ]
        while True:
            var arguments: List[String] = [
                String(visibility_timeout_sec),
                delivery_token,
            ]
            var body = self._client.eval_optional_text(
                (
                    "local id = redis.call('RPOP', KEYS[1]); if id == false"
                    " then return false end; local body = redis.call('HGET',"
                    " KEYS[3], id); if body == false then return false end;"
                    " local now = redis.call('TIME'); redis.call('LPUSH',"
                    " KEYS[2], id); redis.call('HSET', KEYS[4], id,"
                    " tonumber(now[1]) + tonumber(ARGV[1])); redis.call('HSET',"
                    " KEYS[5], id, ARGV[2]); return body"
                ),
                keys,
                arguments,
            )
            if body is not None:
                return self._parse_envelope(body.value(), queue, delivery_token)
            var remaining = stop_at - Float64(py=time.monotonic())
            if timeout_sec > 0 and remaining <= 0:
                return None
            var delay = 0.05
            if timeout_sec > 0 and remaining < delay:
                delay = remaining
            _ = time.sleep(delay)

    def ack(self, msg: TaskMessage) raises -> Bool:
        """Atomically acknowledge only the delivery represented by ``msg``."""
        if msg.delivery_token == "":
            return False
        var keys: List[String] = [
            self._r_inflight_key(msg.queue),
            self._r_msgs_key(msg.queue),
            self._r_lease_key(msg.queue),
            self._r_delivery_key(msg.queue),
        ]
        var arguments: List[String] = [msg.id, msg.delivery_token]
        return (
            self._client.eval_int(
                (
                    "if redis.call('HGET', KEYS[4], ARGV[1]) ~= ARGV[2] then"
                    " return 0 end local removed = redis.call('LREM', KEYS[1],"
                    " 1, ARGV[1]); if removed == 0 then return 0 end;"
                    " redis.call('HDEL', KEYS[2], ARGV[1]); redis.call('HDEL',"
                    " KEYS[3], ARGV[1]); redis.call('HDEL', KEYS[4], ARGV[1]);"
                    " return 1"
                ),
                keys,
                arguments,
            )
            == 1
        )

    def reclaim_expired(self, queue: String, limit: Int = 100) raises -> Int:
        """Atomically return up to ``limit`` lease-expired tasks to ready."""
        if limit <= 0:
            return 0
        var keys: List[String] = [
            self._r_ready_key(queue),
            self._r_inflight_key(queue),
            self._r_lease_key(queue),
            self._r_delivery_key(queue),
        ]
        var arguments: List[String] = [String(limit)]
        return self._client.eval_int(
            (
                "local now = tonumber(redis.call('TIME')[1]); local ids ="
                " redis.call('LRANGE', KEYS[2], 0, tonumber(ARGV[1]) - 1);"
                " local moved = 0; for _, id in ipairs(ids) do local deadline ="
                " redis.call('HGET', KEYS[3], id); if deadline == false or"
                " tonumber(deadline) <= now then if redis.call('LREM', KEYS[2],"
                " 1, id) > 0 then redis.call('LPUSH', KEYS[1], id);"
                " redis.call('HDEL', KEYS[3], id); redis.call('HDEL', KEYS[4],"
                " id); moved = moved + 1 end end end; return moved"
            ),
            keys,
            arguments,
        )

    def fail_reliable(self, msg: TaskMessage, error: String) raises -> Bool:
        """Re-queue a failed reserved task, or move it to the DLQ.

        True when it landed on ``<queue>:dlq`` (attempts exhausted) — the
        same dead-letter queue the plain path uses, so existing DLQ tooling
        and metrics see both.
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
        if msg.delivery_token == "":
            return False
        var body = self._envelope_to_text(env)
        var keys: List[String] = [
            self._r_inflight_key(msg.queue),
            self._r_msgs_key(msg.queue),
            self._r_lease_key(msg.queue),
            self._r_delivery_key(msg.queue),
            self._r_ready_key(msg.queue),
            self._dlq_key(msg.queue),
        ]
        var arguments: List[String] = [
            msg.id,
            msg.delivery_token,
            body,
            String(1 if new_attempts >= msg.max_attempts else 0),
        ]
        var result = self._client.eval_int(
            (
                "if redis.call('HGET', KEYS[4], ARGV[1]) ~= ARGV[2] then return"
                " 0 end local removed = redis.call('LREM', KEYS[1], 1,"
                " ARGV[1]); if removed == 0 then return 0 end;"
                " redis.call('HDEL', KEYS[3], ARGV[1]); redis.call('HDEL',"
                " KEYS[4], ARGV[1]); if ARGV[4] == '1' then redis.call('HDEL',"
                " KEYS[2], ARGV[1]); redis.call('LPUSH', KEYS[6], ARGV[3]);"
                " return 2 end; redis.call('HSET', KEYS[2], ARGV[1], ARGV[3]);"
                " redis.call('LPUSH', KEYS[5], ARGV[1]); return 1"
            ),
            keys,
            arguments,
        )
        return result == 2

    def pending_reliable(self, queue: String) raises -> Int:
        """Tasks waiting on the reliable queue (excludes in-flight ones)."""
        return self._client.llen(self._r_ready_key(queue))

    def inflight(self, queue: String) raises -> Int:
        """Tasks currently reserved and not yet acked."""
        return self._client.llen(self._r_inflight_key(queue))

    def flush_reliable(self, queue: String) raises:
        """Drop every reliable task for ``queue``, acked or not.

        Leaves the dead-letter queue alone on purpose — both paths share
        ``<queue>:dlq``, and deleting it here would quietly discard
        evidence from the plain queue too.  Use :meth:`flush` for that.
        """
        _ = self._client.delete(self._r_ready_key(queue))
        _ = self._client.delete(self._r_inflight_key(queue))
        _ = self._client.delete(self._r_msgs_key(queue))
        _ = self._client.delete(self._r_lease_key(queue))
        _ = self._client.delete(self._r_delivery_key(queue))


# ── Worker ────────────────────────────────────────────────────────────────


struct QueueWorker(Movable):
    """Consumes one queue through a handler loop with retry/DLQ semantics.

    The handler is a plain function ``fn(TaskMessage) raises -> Bool``.
    Return True to acknowledge the task, False or raise to schedule a retry
    (envelope is re-queued; it lands on the DLQ once ``max_attempts`` is
    reached).  Run the loop synchronously with :meth:`run_forever`, or poll
    with :meth:`process_once`.

    On a reliable broker that "acknowledged" is a real call: the task was
    only *reserved*, so it is acked for you when the handler returns True.
    Since 4.0.0 that is the default broker — without the ack the lease
    would expire and the finished task would be handed out again.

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
        mut self,
        queue: String,
        handler: def(TaskMessage) raises thin -> Bool,
        timeout_sec: Int = 1,
        stop: Optional[Pointer[Atomic[UInt8], MutUntrackedOrigin]] = None,
    ) raises:
        """Consume ``queue`` forever until the stop flag is raised.

        Each message is processed and retried/DLQed by the broker.  The
        optional ``stop`` flag is a heap-allocated atomic cell; callers can
        set it from another thread (or signal handler) to break the loop.
        """
        var backoff = 0.25
        while True:
            if stop is not None and Bool(
                stop.value()[].load[ordering=Ordering.ACQUIRE]()
            ):
                break
            try:
                var msg = self._broker.consume(queue, timeout_sec)
                if msg is None:
                    continue
                self._handle(msg.value(), handler)
            except e:
                # Any raise here used to escape the loop and kill the
                # consumer thread: one Redis outage (or one history
                # write hiccup) took the queue down until process
                # restart, with no signal beyond the dead thread.
                # Connection errors are repaired and retried with
                # backoff; anything else is logged and skipped — a
                # poison message must not take the queue with it.
                var err = String(e)
                Python.import_module("sys").stderr.write(
                    "nova.tasks.worker: consume failed ("
                    + err
                    + "); continuing\n"
                )
                if err.find("redis:") == 0:
                    try:
                        self.reconnect_broker()
                    except reconnect_err:
                        Python.import_module("sys").stderr.write(
                            "nova.tasks.worker: reconnect failed ("
                            + String(reconnect_err)
                            + ")\n"
                        )
                    _ = Python.import_module("time").sleep(backoff)

    def reconnect_broker(mut self) raises:
        """Re-establish this worker's broker connection (see
        :meth:`TaskBroker.reconnect`)."""
        self._broker.reconnect()

    def close_broker(mut self):
        """Close the broker connection (recovery tests use this to
        simulate a Redis outage)."""
        self._broker.close()

    def _history_write(
        self,
        method_name: String,
        msg: TaskMessage,
        err: String = "",
    ) raises:
        """One history write, logged to stderr on failure.

        History recording goes through the per-record Redis lock (up to
        8 s of retries) and can raise on a broken connection. It must
        never decide whether the task gets acknowledged: on the plain
        path the task has already left the queue, so a raise between
        consume and ``retry_or_dlq`` lost the task outright.
        """
        if self._history is None:
            return
        try:
            if method_name == "started":
                _ = self._history.value().record_started(msg, self._worker_name)
            elif method_name == "succeeded":
                _ = self._history.value().record_succeeded(msg, self._worker_name)
            else:
                _ = self._history.value().record_failed(msg, self._worker_name, err)
        except e:
            Python.import_module("sys").stderr.write(
                "nova.tasks.worker: history."
                + method_name
                + " failed ("
                + String(e)
                + "); continuing\n"
            )


    def _handle(
        self,
        msg: TaskMessage,
        handler: def(TaskMessage) raises thin -> Bool,
    ) raises:
        self._history_write("started", msg)
        var ok = False
        var err = String()
        try:
            ok = handler(msg)
        except e:
            err = String(e)
        if ok:
            self._history_write("succeeded", msg)
            if self._broker.is_reliable():
                # On the plain path the task left the queue when it was
                # consumed. On the reliable one it was only *reserved* —
                # and since 4.0.0 that is the default — so "handled" has to
                # be said out loud, or the lease expires and the same task
                # is delivered again.
                _ = self._broker.ack(msg)
            return
        if err == "":
            err = "handler returned False"
        self._history_write("failed", msg, err)
        _ = self._broker.retry_or_dlq(msg, err)


# ── Reliable worker (V2-17) ───────────────────────────────────────────────


struct ReliableQueueWorker(Movable):
    """Consume a queue through reserve → ack, so a crash does not eat work.

    Same shape as :class:`QueueWorker` (same handler contract, same
    ``history`` recording), but every message is reserved rather than
    popped: it stays on the server until :meth:`TaskBroker.ack` removes it,
    and a task whose handler never returns — because the process was
    killed — goes back to the ready list once its visibility timeout
    expires.

    The loop also sweeps expired leases itself every
    ``reclaim_interval_sec``; set it to 0 to do that from elsewhere.
    Carries the same at-least-once caveat :meth:`TaskBroker.reclaim_expired`
    does: a very slow handler can see its task redelivered.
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
        visibility_timeout_sec: Int = 30,
    ) raises -> Bool:
        """Reserve and run at most one message; False when nothing arrived."""
        var maybe = self._broker.reserve(
            queue, timeout_sec, visibility_timeout_sec
        )
        if maybe is None:
            return False
        self._handle(maybe.value(), handler)
        return True

    def run_forever(
        mut self,
        queue: String,
        handler: def(TaskMessage) raises thin -> Bool,
        timeout_sec: Int = 1,
        visibility_timeout_sec: Int = 30,
        reclaim_interval_sec: Int = 10,
        stop: Optional[Pointer[Atomic[UInt8], MutUntrackedOrigin]] = None,
    ) raises:
        """Reserve and handle messages until the stop flag is raised."""
        var next_sweep = self._broker._now_epoch() + reclaim_interval_sec
        var backoff = 0.25
        while True:
            if stop is not None and Bool(
                stop.value()[].load[ordering=Ordering.ACQUIRE]()
            ):
                break
            try:
                if (
                    reclaim_interval_sec > 0
                    and self._broker._now_epoch() >= next_sweep
                ):
                    _ = self._broker.reclaim_expired(queue)
                    next_sweep = self._broker._now_epoch() + reclaim_interval_sec
                var maybe = self._broker.reserve(
                    queue, timeout_sec, visibility_timeout_sec
                )
                if maybe is None:
                    continue
                self._handle(maybe.value(), handler)
            except e:
                # Same recovery contract as QueueWorker.run_forever: a
                # raise here killed the consumer thread for good.
                var err = String(e)
                Python.import_module("sys").stderr.write(
                    "nova.tasks.worker: reserve failed ("
                    + err
                    + "); continuing\n"
                )
                if err.find("redis:") == 0:
                    try:
                        self.reconnect_broker()
                    except reconnect_err:
                        Python.import_module("sys").stderr.write(
                            "nova.tasks.worker: reconnect failed ("
                            + String(reconnect_err)
                            + ")\n"
                        )
                    _ = Python.import_module("time").sleep(backoff)

    def reconnect_broker(mut self) raises:
        """Re-establish this worker's broker connection (see
        :meth:`TaskBroker.reconnect`)."""
        self._broker.reconnect()

    def close_broker(mut self):
        """Close the broker connection (recovery tests use this to
        simulate a Redis outage)."""
        self._broker.close()

    def _history_write(
        self,
        method_name: String,
        msg: TaskMessage,
        err: String = "",
    ) raises:
        """One history write, logged to stderr on failure.

        Same contract as :class:`QueueWorker._history_write`: history
        recording must never decide whether the task is acked or
        failed-over, because the reservation still belongs to us here
        and a raise before ``fail_reliable`` would stall the lease
        until expiry.
        """
        if self._history is None:
            return
        try:
            if method_name == "started":
                _ = self._history.value().record_started(msg, self._worker_name)
            elif method_name == "succeeded":
                _ = self._history.value().record_succeeded(msg, self._worker_name)
            else:
                _ = self._history.value().record_failed(msg, self._worker_name, err)
        except e:
            Python.import_module("sys").stderr.write(
                "nova.tasks.worker: history."
                + method_name
                + " failed ("
                + String(e)
                + "); continuing\n"
            )


    def _handle(
        self,
        msg: TaskMessage,
        handler: def(TaskMessage) raises thin -> Bool,
    ) raises:
        self._history_write("started", msg)
        var ok = False
        var err = String()
        try:
            ok = handler(msg)
        except e:
            err = String(e)
        if ok:
            self._history_write("succeeded", msg)
            _ = self._broker.ack(msg)
            return
        if err == "":
            err = "handler returned False"
        self._history_write("failed", msg, err)
        _ = self._broker.fail_reliable(msg, err)
