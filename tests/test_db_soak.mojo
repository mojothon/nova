# ── External-DB soak: long-run + concurrency (PostgreSQL) ───────────
# Closes the other half of gap #2 ("PG/MySQL 只跑过 docker 冒烟: 没有
# 长时间、高并发或故障注入测试").  test_db_faults.mojo covers the
# deterministic single-fault half; this one covers sustained load.
#
# WHY THIS IS PROCESSES AND NOT THREADS
#
# nova's PG pool wraps psycopg2, so it is a PythonObject.  nova's only
# in-process concurrency primitive is `run_blocking`, and its own
# thread-safety notes say the offload thread "does not hold the Python
# GIL" -- work touching Python interop may not run there.  A pool call
# from a `run_blocking` thread is therefore unsupported by construction,
# not merely untested.  Nova's answer is the production one: N worker
# processes, each with its own pool (scripts/db_soak.sh runs N of these
# concurrently).  So:
#
#   in-process  : long run   -- rounds of acquire/query/release, watching
#                              for growth (this file)
#   cross-process: concurrency -- N of these at once, watching the server's
#                              connection count (db_soak.sh)
#
# WHAT GROWTH MEANS HERE
#
#   backends: if a release closed its connection instead of pooling it,
#             every round would open a new backend.  A pool that works
#             reuses a handful for the whole run, so the OLDEST backend
#             must be nearly as old as the run itself.
#   fds     : a socket per leaked connection, so fds track connections.
#             Sampled per 100 rounds; must be flat after warm-up.
#   owner   : `set_config('nova.soak_owner', ..., false)` is session
#             scoped, so a connection handed to two borrowers at once
#             would show the other one's name when read back.
#
# Environment:
#   NOVA_TEST_PG_URL   base URL; ?application_name=nova_soak_<id> is appended
#   NOVA_SOAK_ROUNDS   acquire/release rounds          (default 500)
#   NOVA_SOAK_MAX      pool max_size                   (default 4)
#   NOVA_SOAK_WORKER   this process's id, e.g. "w0"    (default "w0")
#
# Run: NOVA_SOAK_WORKER=w0 pixi run mojo run -I src tests/test_db_soak.mojo

from std.collections import List
from std.python import Python, PythonObject
from nova.orm.rowvalue import DbValue

from nova.orm.postgres import PostgresDriver
from nova.orm.pool import ConnectionPool
from nova.testing.check import check


def _env_or(key: String, fallback: String) raises -> String:
    var os = Python.import_module("os")
    var s = Python.evaluate("lambda a: str(a)")
    return String(s(os.environ.get(key, fallback)))


def _env_int(key: String, fallback: Int) raises -> Int:
    var os = Python.import_module("os")
    return Int(py=os.environ.get(key, fallback))


def _now() raises -> Float64:
    var time = Python.import_module("time")
    return Float64(py=time.time())


def _fd_count() raises -> Int:
    """Open descriptors for this process -- a socket per live connection."""
    var os = Python.import_module("os")
    return Int(py=len(os.listdir("/proc/self/fd")))


def main() raises:
    var base_url = _env_or(
        "NOVA_TEST_PG_URL", "postgresql://nova:nova@127.0.0.1:15432/nova_db"
    )
    var rounds = _env_int("NOVA_SOAK_ROUNDS", 500)
    var max_size = _env_int("NOVA_SOAK_MAX", 4)
    var worker = _env_or("NOVA_SOAK_WORKER", "w0")

    # application_name is how the sampler in db_soak.sh tells our
    # connections apart from the server's own background workers.
    var url = base_url + "?application_name=nova_soak_" + worker

    if not _reachable(base_url):
        print("SKIP: psycopg2 missing or PostgreSQL unreachable at " + base_url)
        return

    var observer = PostgresDriver.connect(base_url)
    var pool = ConnectionPool.connect(url, min_size=1, max_size=max_size, timeout=5.0)

    # Warm the pool up to max_size.  A serial borrower never makes a pool
    # open a second connection -- it hands the same one back each time --
    # so without this the reuse assertion below would be measuring a pool
    # that never grew.  Borrowing them all at once also checks the ceiling
    # from the other side: the fault suite proves acquire() RAISES past
    # max_size, this proves the pool actually OPENS max_size.
    var held = Python.list()
    for _ in range(max_size):
        held.append(pool.acquire())
    var at_ceiling = observer.fetch_one(
        "SELECT count(*) FROM pg_stat_activity WHERE application_name ="
        " 'nova_soak_" + worker + "'",
        List[DbValue](),
    )
    check(
        at_ceiling[0].as_int() == max_size,
        "soak: " + worker + " borrowed max_size=" + String(max_size)
        + " but the server sees " + String(at_ceiling[0].as_int())
        + " backends -- the pool did not grow to its ceiling",
    )
    # Hold them.  db_soak.sh sets this so that every worker sits at its
    # ceiling for a couple of seconds at the same time: without a hold,
    # the borrow-and-release above is over in milliseconds and the
    # sampler sees whatever the serial loop happens to be using (one
    # connection per worker).  A ceiling assertion measured at 5/16 is not
    # a ceiling assertion at all.
    # environ hands back a string, so it goes through Python's float() --
    # Float64(py=...) will not take "3".
    var os_mod = Python.import_module("os")
    var to_float = Python.evaluate("lambda s: float(s)")
    var hold = Float64(py=to_float(os_mod.environ.get("NOVA_SOAK_HOLD_S", "0")))
    if hold > 0.0:
        Python.import_module("time").sleep(hold)

    for i in range(max_size):
        pool.release(held[i])

    var started = _now()
    var warmup = rounds // 5  # first 20%: the pool is still filling up
    var fd_warm: Int = -1
    var fd_max: Int = 0
    var fd_min: Int = 0
    var sampled = 0

    for r in range(rounds):
        var conn = pool.acquire()
        var cur = conn.cursor()

        # Session-scoped: survives the release's rollback, so it is still
        # ours next round, and it would be the other borrower's name if
        # the pool had handed this backend out twice.
        cur.execute("SELECT set_config('nova.soak_owner', '" + worker + "', false)")
        cur.execute("SELECT 1")
        _ = cur.fetchone()
        cur.execute("SELECT current_setting('nova.soak_owner')")
        var owner = String(Python.evaluate("lambda r: r[0]")(cur.fetchone()))
        if owner != worker:
            check(
                False,
                "soak round " + String(r) + ": connection was handed to two"
                " borrowers at once (owner reads " + owner + ")",
            )

        pool.release(conn)

        if r % 100 == 0:
            var fd = _fd_count()
            sampled += 1
            if r >= warmup:
                if fd_warm < 0:
                    fd_warm = fd
                    fd_max = fd
                    fd_min = fd
                if fd > fd_max:
                    fd_max = fd
                if fd < fd_min:
                    fd_min = fd

    var elapsed = _now() - started

    # 1) The oldest backend must be nearly as old as the run.  A pool that
    #    closed and reopened per round would show a backend_start from the
    #    last few rounds no matter how long we ran.
    # Inlined: `fetch_one` is a `mut` method and a `def` parameter cannot
    # be declared `inout`, so this one does not go through a helper.
    var stats = observer.fetch_one(
        "SELECT count(*), extract(epoch from min(backend_start))"
        " FROM pg_stat_activity WHERE application_name = 'nova_soak_"
        + worker
        + "'",
        List[DbValue](),
    )
    var live = stats[0].as_int()
    var oldest = stats[1].as_float() if not stats[1].is_null() else 0.0
    var age = _now() - oldest

    check(
        live <= max_size,
        "soak: " + worker + " holds " + String(live) + " backends, max_size is "
        + String(max_size) + " -- the pool is over-issuing",
    )
    check(
        age >= elapsed * 0.8,
        "soak: " + worker + "'s oldest backend is " + _fmt(age)
        + "s old but the run took " + _fmt(elapsed)
        + "s -- connections are being rebuilt instead of reused",
    )

    # 2) Descriptors must be flat once the pool has filled.
    check(
        sampled >= 2,
        "soak: too few samples to say anything about growth (rounds="
        + String(rounds) + ")",
    )
    check(
        fd_max - fd_min <= 3,
        "soak: " + worker + "'s fds moved " + String(fd_min) + " -> "
        + String(fd_max) + " after warm-up -- a connection per round is"
        " leaking",
    )

    # 3) The pool must still be usable after all that.
    var last = pool.acquire()
    var lcur = last.cursor()
    lcur.execute("SELECT 1")
    _ = lcur.fetchone()
    pool.release(last)
    pool.close()
    observer.close()

    print(
        "PASS: soak " + worker + " (" + String(rounds) + " rounds, max_size="
        + String(max_size) + ", " + _fmt(elapsed) + "s, " + String(live)
        + " backends, oldest " + _fmt(age) + "s, fds " + String(fd_min) + "-"
        + String(fd_max) + ")"
    )


def _reachable(url: String) raises -> Bool:
    # 两个失败原因分开报。合并成一句「psycopg2 missing or unreachable」时,
    # 2026-11-03 的 CI 只给出「peak 0」—— 既看不出是驱动没导入,还是容器没起,
    # 两者要修的完全是不同的东西。
    try:
        _ = Python.import_module("psycopg2")
    except:
        print("SKIP: psycopg2 is not importable inside the mojo runtime")
        return False
    try:
        var probe = PostgresDriver.connect(url)
        probe.close()
    except:
        print("SKIP: PostgreSQL not reachable at " + url)
        return False
    return True


def _scalar(v: PythonObject) raises -> Int:
    return Int(py=v)


def _not_none(v: PythonObject) raises -> Bool:
    try:
        return String(Python.evaluate("lambda x: str(x)")(v)) != "None"
    except:
        return False


def _fmt(v: Float64) raises -> String:
    var s = Python.evaluate("lambda v: f'{v:.1f}'")
    return String(s(v))
