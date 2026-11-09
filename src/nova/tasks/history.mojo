"""Redis-backed task execution history with a status query API.

``TaskHistory`` persists a per-task record — queue, payload, status
(``pending`` / ``running`` / ``succeeded`` / ``failed``), attempt counts,
timing (created / started / finished, duration) and the last error — in
Redis, alongside the broker.  It reuses the exact command surface already
exposed by :class:`RedisClient` (SET / GET / LPUSH / LREM / LRANGE / LLEN /
DEL / KEYS), so no RESP protocol extension is needed:

- one record key  ``nova:tasks:history:<task-id>``      (JSON text)
- an id list      ``nova:tasks:history:ids``            (newest first)
- per-status list ``nova:tasks:history:status:<status>`` (for filtering)

Write through :meth:`TaskHistory.record` (or the ``record_started`` /
``record_succeeded`` / ``record_failed`` helpers) as a task moves through
its lifecycle; read with :meth:`get`, :meth:`query` and :meth:`count`.
``QueueWorker`` records automatically when given a ``history`` on
construction.

Quick start::

    from nova.tasks.broker import TaskBroker, QueueWorker
    from nova.tasks.history import TaskHistory, TASK_STATUS_FAILED

    var broker = TaskBroker.connect("127.0.0.1", 6379)
    var history = TaskHistory.connect("127.0.0.1", 6379)

    # Manual recording (running -> succeeded / failed)
    var worker = QueueWorker(broker, "mailer", history)
    worker.run_forever("jobs", handle_job)   # records started/succeeded/failed

    # Status query — newest first, paginated
    var failed = history.query(status=TASK_STATUS_FAILED, limit=20)
    var n_failed = history.count(status=TASK_STATUS_FAILED)

Status names are exposed as ``TASK_STATUS_*`` module constants; any other
string (e.g. ``"cancelled"``) is also accepted by :meth:`record`.  Like
``TaskBroker``, ``TaskHistory`` owns its ``RedisClient`` exclusively —
call :meth:`close` explicitly (move semantics make automatic close on
destroy unsafe, see :class:`RedisClient`).
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.tasks.types import TaskMessage
from nova.tasks.redis_client import RedisClient
from nova.core.datetime import now_utc_isoformat, iso_diff_ms


# ── Status constants ───────────────────────────────────────────────────────

comptime TASK_STATUS_PENDING: String = "pending"
comptime TASK_STATUS_RUNNING: String = "running"
comptime TASK_STATUS_SUCCEEDED: String = "succeeded"
comptime TASK_STATUS_FAILED: String = "failed"


# ── Task record ────────────────────────────────────────────────────────────

struct TaskRecord(Movable, Copyable):
    """A snapshot of one task's execution history entry.

    Records are plain values copied out of Redis on read; ``payload`` is
    the JSON text of the original payload (same convention as
    :class:`~nova.tasks.types.TaskMessage`).
    """

    var id: String
    var queue: String
    var payload: String
    var status: String
    var attempts: Int
    var max_attempts: Int
    var created_at: String
    var started_at: String
    var finished_at: String
    var duration_ms: Int
    var error: String
    var worker: String

    def __init__(
        out self,
        var id: String,
        var queue: String,
        var payload: String,
        var status: String,
        attempts: Int,
        max_attempts: Int,
        var created_at: String,
        var started_at: String,
        var finished_at: String,
        duration_ms: Int,
        var error: String,
        var worker: String,
    ):
        self.id = id^
        self.queue = queue^
        self.payload = payload^
        self.status = status^
        self.attempts = attempts
        self.max_attempts = max_attempts
        self.created_at = created_at^
        self.started_at = started_at^
        self.finished_at = finished_at^
        self.duration_ms = duration_ms
        self.error = error^
        self.worker = worker^


# ── History store ──────────────────────────────────────────────────────────

struct TaskHistory(Movable):
    """Redis-backed execution history + status query API.

    Backing keys are namespaced under ``nova:tasks:history:*`` (records),
    ``nova:tasks:history:ids`` (global newest-first order) and
    ``nova:tasks:history:status:<status>`` (per-status indexes).  Records
    are serialized as JSON text through Python's ``json`` module, matching
    the rest of ``nova.tasks``; all Redis traffic flows through the
    pure-Mojo :class:`RedisClient`.
    """

    var _client: RedisClient
    var _json: PythonObject

    def __init__(out self) raises:
        self._client = RedisClient()
        self._json = PythonObject(None)

    def __init__(out self, *, deinit move: Self):
        self._client = move._client^
        self._json = move._json

    @staticmethod
    def connect(host: String = "127.0.0.1", port: Int = 6379) raises -> Self:
        """Connect to a Redis server and prepare the history store."""
        var h = Self()
        h._client = RedisClient.connect(host, port)
        h._json = Python.import_module("json")
        return h^

    def close(mut self):
        """Close the underlying Redis connection.

        Covenant: idempotent and never raises (delegates to
        :class:`RedisClient.close`, which has the same contract).
        """
        self._client.close()

    def ping(self) raises -> Bool:
        """Round-trip health check."""
        return self._client.ping()

    # ── key helpers ─────────────────────────────────────────────────────

    def _record_key(self, task_id: String) -> String:
        return "nova:tasks:history:" + task_id

    def _status_key(self, status: String) -> String:
        return "nova:tasks:history:status:" + status

    def _ids_key(self) -> String:
        return "nova:tasks:history:ids"

    # ── serialization ───────────────────────────────────────────────────

    def _now_iso(self) raises -> String:
        return now_utc_isoformat()

    def _build_record(
        self,
        task_id: String,
        queue: String,
        payload: String,
        status: String,
        attempts: Int,
        max_attempts: Int,
        created_at: String,
        started_at: String,
        finished_at: String,
        duration_ms: Int,
        error: String,
        worker: String,
    ) raises -> PythonObject:
        var rec = Python.dict()
        rec["id"] = PythonObject(task_id)
        rec["queue"] = PythonObject(queue)
        rec["payload"] = PythonObject(payload)
        rec["status"] = PythonObject(status)
        rec["attempts"] = PythonObject(attempts)
        rec["max_attempts"] = PythonObject(max_attempts)
        rec["created_at"] = PythonObject(created_at)
        rec["started_at"] = PythonObject(started_at)
        rec["finished_at"] = PythonObject(finished_at)
        rec["duration_ms"] = PythonObject(duration_ms)
        rec["error"] = PythonObject(error)
        rec["worker"] = PythonObject(worker)
        return rec

    def _record_to_text(self, rec: PythonObject) raises -> String:
        return String(self._json.dumps(rec))

    def _parse_record(self, body: String) raises -> TaskRecord:
        var obj = self._json.loads(PythonObject(body))
        return TaskRecord(
            String(obj["id"]),
            String(obj["queue"]),
            String(obj["payload"]),
            String(obj["status"]),
            Int(py=obj["attempts"]),
            Int(py=obj["max_attempts"]),
            String(obj["created_at"]),
            String(obj["started_at"]),
            String(obj["finished_at"]),
            Int(py=obj["duration_ms"]),
            String(obj["error"]),
            String(obj["worker"]),
        )

    def _compute_duration(self, started_at: String, finished_at: String) raises -> Int:
        return iso_diff_ms(started_at, finished_at)

    # ── write ───────────────────────────────────────────────────────────

    # Lua for the lock: SET NX PX on acquire, compare-and-delete on
    # release. Release must be owner-checked or a slow writer whose lease
    # expired deletes the *next* writer's lock.
    comptime LOCK_ACQUIRE_LUA = (
        "if redis.call('set', KEYS[1], ARGV[1], 'NX', 'PX', ARGV[2]) "
        "then return 1 else return 0 end"
    )
    comptime LOCK_RELEASE_LUA = (
        "if redis.call('get', KEYS[1]) == ARGV[1] then "
        "return redis.call('del', KEYS[1]) else return 0 end"
    )

    def _record_lock_key(self, task_id: String) -> String:
        """The per-record lock key guarding read-merge-write on *task_id*."""
        return "nova:tasks:history:lock:" + task_id

    def _acquire_record_lock(
        self, keys: List[String], arguments: List[String]
    ) raises -> Int:
        """Try once to take the record lock (Lua SET NX PX). 1 = taken."""
        return self._client.eval_int(
            Self.LOCK_ACQUIRE_LUA, keys, arguments
        )

    def _release_record_lock(
        self, keys: List[String], arguments: List[String]
    ) raises -> Int:
        """Release the record lock if the caller still owns it. 1 = freed."""
        return self._client.eval_int(
            Self.LOCK_RELEASE_LUA, keys, arguments
        )

    def record(
        self,
        msg: TaskMessage,
        status: String,
        worker: String = "",
        error: String = "",
        duration_ms: Int = -1,
    ) raises -> String:
        """Write (or update) the execution record for ``msg``; returns its id.

        The record is merged with any previous record for the same task id
        (created/started/finished timestamps and the attempt count are
        preserved across transitions).  ``status == running`` stamps
        ``started_at`` once; ``succeeded`` / ``failed`` stamp ``finished_at``
        and derive ``duration_ms`` from the timestamps unless given.  The
        task id is added to the per-status index (removed from the previous
        one) and to the global newest-first list on first sight.

        The whole read-merge-write runs under a per-record lock (SET NX
        PX + owner-checked release): two workers recording the same task
        used to interleave and lose attempts/timestamps, and the
        lrem/lpush index migration could leave the id in both status
        indexes. The lock has a 5 s lease; a crashed holder frees it on
        expiry, and an acquire that still times out writes unlocked (the
        pre-lock behaviour) but says so on stderr.
        """
        from nova.core.rand import random_hex

        var lock_keys = List[String]()
        lock_keys.append(self._record_lock_key(msg.id)^)
        var token = random_hex(8)
        var lock_args = List[String]()
        lock_args.append(token^)
        lock_args.append("5000")
        var acquired = False
        # 800 x 10 ms ≈ 8 s > the 5 s lease, so a crashed holder's lock
        # always has time to expire before we give up.
        var waits = 800
        while waits > 0:
            if self._acquire_record_lock(lock_keys, lock_args) == 1:
                acquired = True
                break
            _ = Python.import_module("time").sleep(0.01)
            waits -= 1
        if not acquired:
            Python.import_module("sys").stderr.write(
                "nova.tasks.history: record lock timeout for "
                + msg.id
                + "; writing unlocked\n"
            )
        try:
            return self._record_locked(msg, status, worker, error, duration_ms, lock_keys, lock_args)
        except e:
            _ = self._release_record_lock(lock_keys, lock_args)
            raise e

    def _record_locked(
        self,
        msg: TaskMessage,
        status: String,
        worker: String,
        error: String,
        duration_ms: Int,
        lock_keys: List[String],
        lock_args: List[String],
    ) raises -> String:
        """The critical section of :meth:`record` (caller holds the lock)."""
        var old = self.get(msg.id)
        var created_at = msg.created_at
        var started_at = String()
        var finished_at = String()
        var attempts = msg.attempts
        var dur = duration_ms
        if old is not None:
            created_at = old.value().created_at
            started_at = old.value().started_at
            finished_at = old.value().finished_at
            if msg.attempts > old.value().attempts:
                attempts = msg.attempts
        if status == TASK_STATUS_RUNNING and started_at == "":
            started_at = self._now_iso()
        elif status == TASK_STATUS_SUCCEEDED or status == TASK_STATUS_FAILED:
            if started_at == "":
                started_at = self._now_iso()
            finished_at = self._now_iso()
            if dur < 0:
                try:
                    dur = self._compute_duration(started_at, finished_at)
                except e:
                    dur = -1
        var rec = self._build_record(
            msg.id,
            msg.queue,
            msg.payload,
            status,
            attempts,
            msg.max_attempts,
            created_at,
            started_at,
            finished_at,
            dur,
            error,
            worker,
        )
        var body = self._record_to_text(rec)
        _ = self._client.set(self._record_key(msg.id), body)
        if old is not None:
            _ = self._client.lrem(self._status_key(old.value().status), 1, msg.id)
        _ = self._client.lpush(self._status_key(status), msg.id)
        if old is None:
            _ = self._client.lpush(self._ids_key(), msg.id)
        _ = self._release_record_lock(lock_keys, lock_args)
        return msg.id

    def record_started(
        self, msg: TaskMessage, worker: String = ""
    ) raises -> String:
        """Record that a task started executing (status ``running``)."""
        return self.record(msg, TASK_STATUS_RUNNING, worker)

    def record_succeeded(
        self,
        msg: TaskMessage,
        worker: String = "",
        duration_ms: Int = -1,
    ) raises -> String:
        """Record a successful finish (status ``succeeded``)."""
        return self.record(msg, TASK_STATUS_SUCCEEDED, worker, "", duration_ms)

    def record_failed(
        self,
        msg: TaskMessage,
        worker: String = "",
        error: String = "",
        duration_ms: Int = -1,
    ) raises -> String:
        """Record a failed finish (status ``failed``, with the error text)."""
        return self.record(msg, TASK_STATUS_FAILED, worker, error, duration_ms)

    # ── read ────────────────────────────────────────────────────────────

    def get(self, task_id: String) raises -> Optional[TaskRecord]:
        """Read one record by task id; None when it has never been recorded."""
        var body = self._client.get(self._record_key(task_id))
        if body is None:
            return None
        return self._parse_record(body.value())

    def _ids_for(self, status: Optional[String] = None) raises -> List[String]:
        if status is not None:
            return self._client.lrange(self._status_key(status.value()), 0, -1)
        return self._client.lrange(self._ids_key(), 0, -1)

    def query(
        self,
        status: Optional[String] = None,
        queue: Optional[String] = None,
        limit: Int = 50,
        offset: Int = 0,
    ) raises -> List[TaskRecord]:
        """Return matching records, newest first, with ``limit``/``offset``.

        Filter by ``status`` and/or ``queue``; records are ordered newest
        first (the order in which their most recent state was recorded).
        """
        var ids = self._ids_for(status)
        var out = List[TaskRecord]()
        var skipped = 0
        for i in range(len(ids)):
            var rec = self.get(ids[i])
            if rec is None:
                continue
            if queue is not None and rec.value().queue != queue.value():
                continue
            if skipped < offset:
                skipped += 1
                continue
            if len(out) >= limit:
                break
            out.append(rec.value().copy())
        return out^

    def count(
        self,
        status: Optional[String] = None,
        queue: Optional[String] = None,
    ) raises -> Int:
        """Number of matching records (same filters as :meth:`query`)."""
        if status is not None and queue is None:
            return self._client.llen(self._status_key(status.value()))
        if status is None and queue is None:
            return self._client.llen(self._ids_key())
        var ids = self._ids_for(status)
        var n = 0
        for i in range(len(ids)):
            var rec = self.get(ids[i])
            if rec is None:
                continue
            if queue is not None and rec.value().queue != queue.value():
                continue
            n += 1
        return n

    def clear(self) raises:
        """Delete every history key (records, ids, per-status indexes).

        Maintenance / testing helper; the underlying key space is exactly
        the ``nova:tasks:history:*`` prefix.
        """
        var all_keys = self._client.keys("nova:tasks:history:*")
        for i in range(len(all_keys)):
            _ = self._client.delete(all_keys[i])
