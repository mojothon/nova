"""Integration tests for nova.tasks.history (TaskHistory) + worker hook-in.

Requires a private redis-server on NOVA_REDIS_PORT (default 6399) — the
run_tests.sh harness starts one exactly like the broker/cache sections.
Run directly with:

    NOVA_REDIS_PORT=6399 pixi run mojo run -I src tests/test_redis_history.mojo
"""

from std.python import Python, PythonObject

from nova.tasks.broker import TaskBroker, QueueWorker
from nova.tasks.redis_client import RedisClient
from nova.tasks.history import (
    TaskHistory,
    TASK_STATUS_RUNNING,
    TASK_STATUS_SUCCEEDED,
    TASK_STATUS_FAILED,
)
from nova.tasks.types import TaskMessage


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("ASSERT FAILED: " + msg)


def _ok_handler(msg: TaskMessage) raises -> Bool:
    return True


def _fail_handler(msg: TaskMessage) raises -> Bool:
    if msg.payload.find("boom") >= 0:
        raise Error("boom")
    return False


def main() raises:
    var port = 6399
    var os_mod = Python.import_module("os")
    var port_env = String(os_mod.environ.get("NOVA_REDIS_PORT", ""))
    if port_env != "":
        port = Int(py=port_env)

    var h = TaskHistory.connect("127.0.0.1", port)
    _assert(h.ping(), "history ping")

    var r = RedisClient.connect("127.0.0.1", port)
    _ = r.flushall()

    # ── A. 手动生命周期: started → succeeded ───────────────────────────────
    var msg1 = TaskMessage(
        "t1", "jobs", '{"a": 1}', 1, 3, "2026-08-31T00:00:00+00:00"
    )
    _assert(h.record_started(msg1, "w1") == "t1", "record_started returns id")
    var rec = h.get("t1")
    _assert(rec is not None, "get after started")
    _assert(rec.value().status == TASK_STATUS_RUNNING, "status running")
    _assert(rec.value().started_at != "", "started_at stamped")
    _assert(rec.value().created_at == "2026-08-31T00:00:00+00:00", "created_at preserved")
    _assert(rec.value().queue == "jobs", "queue preserved")
    _assert(rec.value().worker == "w1", "worker preserved")
    _assert(h.count() == 1, "count 1")

    _assert(h.record_succeeded(msg1, "w1", 250) == "t1", "record_succeeded returns id")
    var rec2 = h.get("t1")
    _assert(rec2.value().status == TASK_STATUS_SUCCEEDED, "status succeeded")
    _assert(rec2.value().duration_ms == 250, "duration preserved")
    _assert(rec2.value().finished_at != "", "finished_at stamped")
    _assert(rec2.value().started_at != "", "started_at kept")
    _assert(h.count(status=TASK_STATUS_SUCCEEDED) == 1, "count succeeded 1")
    _assert(h.count(status=TASK_STATUS_RUNNING) == 0, "count running 0 (migrated)")

    # ── B. failed 分支 ─────────────────────────────────────────────────────
    var msg2 = TaskMessage(
        "t2", "jobs", '{"a": 2}', 1, 3, "2026-08-31T00:00:01+00:00"
    )
    _ = h.record_failed(msg2, "w1", "boom")
    var rec3 = h.get("t2")
    _assert(rec3.value().status == TASK_STATUS_FAILED, "status failed")
    _assert(rec3.value().error == "boom", "error text")
    _assert(h.count() == 2, "count 2")

    # ── C. 排序(新在前)与 queue 过滤 ──────────────────────────────────────
    var msg3 = TaskMessage(
        "t3", "emails", '{"e": 1}', 1, 3, "2026-08-31T00:00:02+00:00"
    )
    _ = h.record_started(msg3)
    _ = h.record_succeeded(msg3)
    var qemails = h.query(queue="emails")
    _assert(len(qemails) == 1, "queue filter hits 1")
    _assert(qemails[0].id == "t3", "queue filter record id")
    var qjobs = h.query(queue="jobs")
    _assert(len(qjobs) == 2, "queue filter jobs 2")
    _assert(qjobs[0].id == "t2", "newest first within queue (t2 > t1)")

    # ── D. 分页 limit/offset ───────────────────────────────────────────────
    var page = h.query(limit=2, offset=0)
    _assert(len(page) == 2, "limit 2")
    _assert(page[0].id == "t3", "newest first t3")
    var page2 = h.query(limit=2, offset=2)
    _assert(len(page2) == 1, "offset 2 leaves 1")
    _assert(page2[0].id == "t1", "oldest last t1")

    # ── E. 同状态重复 record: 索引不膨胀 ───────────────────────────────────
    _ = h.record_succeeded(msg3)
    _assert(h.count(status=TASK_STATUS_SUCCEEDED) == 2, "succeeded index no dup")
    _assert(h.count() == 3, "total unchanged")

    # ── F. attempts 提升合并(重试) ────────────────────────────────────────
    var msg1r = TaskMessage(
        "t1", "jobs", '{"a": 1}', 2, 3, "2026-08-31T00:00:00+00:00"
    )
    _ = h.record_started(msg1r)
    var rec5 = h.get("t1")
    _assert(rec5.value().attempts == 2, "attempts advanced")
    _assert(rec5.value().created_at == "2026-08-31T00:00:00+00:00", "created_at kept on retry")

    # ── G. 自动时长(未显式传 duration_ms) ──────────────────────────────────
    _ = h.record_failed(msg1r, "w1", "again")
    var rec6 = h.get("t1")
    _assert(rec6.value().status == TASK_STATUS_FAILED, "t1 failed again")
    _assert(rec6.value().error == "again", "t1 error updated")
    _assert(rec6.value().duration_ms >= 0, "duration auto >= 0")

    # ── H. QueueWorker 集成: 成功/失败自动记录 ─────────────────────────────
    var broker = TaskBroker.connect("127.0.0.1", port)
    var hist = TaskHistory.connect("127.0.0.1", port)
    var hist_view = TaskHistory.connect("127.0.0.1", port)
    _ = broker.enqueue("jobq", '{"ok": true}')
    _ = broker.enqueue("jobq", '{"boom": true}')
    var wh = QueueWorker(broker^, "worker-a", hist^)
    _assert(wh.process_once("jobq", _ok_handler, timeout_sec=2), "worker processed ok")
    var wins = hist_view.query(queue="jobq")
    _assert(len(wins) == 1, "worker recorded ok")
    _assert(wins[0].status == TASK_STATUS_SUCCEEDED, "worker record succeeded")
    _assert(wins[0].worker == "worker-a", "worker name recorded")
    _assert(wins[0].started_at != "", "worker record started_at")

    _assert(wh.process_once("jobq", _fail_handler, timeout_sec=2), "worker processed failing")
    var wfails = hist_view.query(queue="jobq")
    _assert(len(wfails) == 2, "worker recorded both")
    _assert(wfails[0].id != wfails[1].id, "two distinct task ids")
    _assert(wfails[0].status == TASK_STATUS_FAILED, "worker record failed")
    _assert(wfails[0].error == "boom", "worker error text")

    # ── I. clear ───────────────────────────────────────────────────────────
    h.clear()
    _assert(h.count() == 0, "clear empties history")
    _assert(h.get("t1") is None, "clear removes record")
    _assert(h.count(status=TASK_STATUS_FAILED) == 0, "clear drops status indexes")

    print("ALL HISTORY TESTS PASSED")
