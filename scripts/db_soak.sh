#!/usr/bin/env bash
# Dockerized soak for nova's PostgreSQL pool: sustained load, several
# worker processes at once.
#
# Closes the "长时间 / 高并发" half of gap #2.  The split with
# scripts/db_faults.sh is: that one injects a single deterministic fault,
# this one runs the healthy path for long enough and wide enough that
# growth would show up.
#
#   tests/test_db_soak.mojo   one worker process: N rounds of
#                             acquire/query/release, asserting
#                               - the pool opens up to max_size
#                               - the oldest backend is as old as the run
#                                 (connections are reused, not rebuilt)
#                               - descriptors stay flat after warm-up
#                               - a connection is never handed to two
#                                 borrowers at once (session-scoped owner)
#   this script               W of those concurrently, plus a sampler that
#                             watches the server's connection count and
#                             asserts the peak stays within W * max_size
#
# WHY PROCESSES, NOT THREADS: nova's PG pool wraps psycopg2, so it is a
# PythonObject, and nova's only in-process concurrency primitive
# (run_blocking) runs its offload thread without the GIL.  A pool call
# from there is unsupported by construction, not just untested.  Nova's
# answer is the production one: N workers, each with its own pool.
#
# Graceful degradation: prints "SKIP:" and exits 0 when docker, the
# images or the Python driver are unavailable.
set -u

# CI opts into strict mode; local runs keep graceful SKIP behavior by default.
STRICT="${NOVA_DB_STRICT:-0}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE="$ROOT/deploy/docker-compose.db.yml"
SAMPLER=/tmp/nova_soak_sampler.py
PEAK_FILE=/tmp/nova_soak_peak.txt
STOP_FILE=/tmp/nova_soak_stop.flag

WORKERS="${NOVA_SOAK_WORKERS:-4}"
ROUNDS="${NOVA_SOAK_ROUNDS:-2000}"
MAX="${NOVA_SOAK_MAX:-4}"
# Seconds each worker sits at its ceiling before releasing, so the sampler
# can actually observe W*max_size concurrent connections instead of
# catching a millisecond-wide borrow.  Must comfortably exceed the spread
# in worker start-up time (each process compiles separately).
HOLD="${NOVA_SOAK_HOLD_S:-3}"
PG_URL="${NOVA_TEST_PG_URL:-postgresql://nova:nova@127.0.0.1:15432/nova_db}"

case "$STRICT" in
    0|1) ;;
    *) echo "FAIL: NOVA_DB_STRICT must be 0 or 1"; exit 2 ;;
esac

skip() {
    if [ "$STRICT" -eq 1 ]; then
        echo "FAIL: $1 (NOVA_DB_STRICT=1)"
        exit 1
    fi
    echo "SKIP: $1"
    exit 0
}

cd "$ROOT" || exit 2

command -v docker >/dev/null 2>&1 || skip "docker not installed"
docker compose version >/dev/null 2>&1 || skip "docker compose v2 unavailable"

cleanup() {
    touch "$STOP_FILE"
    docker compose -f "$COMPOSE" down >/dev/null 2>&1 || true
}
trap cleanup EXIT
rm -f "$STOP_FILE" "$PEAK_FILE"

pixi run python -c "import psycopg2" >/dev/null 2>&1 \
    || pixi run python -m pip install --quiet psycopg2-binary \
    || skip "cannot install psycopg2-binary (no PyPI access?)"

if ! docker compose -f "$COMPOSE" up -d --wait >/dev/null 2>&1; then
    docker compose -f "$COMPOSE" up -d >/dev/null 2>&1 || skip "compose up failed (offline?)"
    healthy() { [ "$(docker inspect -f '{{.State.Health.Status}}' "$1" 2>/dev/null)" = "healthy" ]; }
    for _ in $(seq 1 60); do
        healthy nova_db_pg && break
        sleep 2
    done
    healthy nova_db_pg || skip "postgres container not healthy"
fi

# The worker is compiled ONCE and the binary is run W times.  The previous
# shape (`"$MOJO" run ...` per worker) paid a JIT compile per process, which
# is both slower and a different code path from every other test in this
# suite -- on 2026-11-03 it crashed inside the compiler runtime locally and
# reported the CI workers as "unreachable" (peak connections: 0), i.e. the
# soak asserted nothing at all while looking like an infrastructure problem.
MOJO="$ROOT/.pixi/envs/default/bin/mojo"
WORKER_BIN=/tmp/nova_soak_worker
[ -x "$MOJO" ] || skip "mojo not found at $MOJO"

# 直接跑二进制（而不是 `pixi run`）就必须自己把它放进 env 的 PATH —— 这一点
# 不直观：Mojo 的内嵌解释器**按 PATH 找 python**，找不到 env 的就把自己挂到系统
# python 上（实测干净环境下落到 /usr/lib/python3.10，sys.path 里当然没有
# psycopg2）。其余数据库脚本都经 `pixi run mojo run`，pixi 顺手把 env 的 bin 放到
# PATH 首位，所以从来没人踩到；只有这里直跑二进制，CI 上于是四个 worker 全部
# `psycopg2 is not importable inside the mojo runtime`（2026-11-03，peak 0）。
export PATH="$ROOT/.pixi/envs/default/bin:$PATH"
export LD_LIBRARY_PATH="$ROOT/.pixi/envs/default/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

echo "--- building soak worker (once for all $WORKERS processes) ---"
if ! pixi run mojo build -I "$ROOT/src" "$ROOT/tests/test_db_soak.mojo" -o "$WORKER_BIN" \
    -Xlinker -L"$ROOT/.pixi/envs/default/lib" -Xlinker -lpython3.14 >/tmp/nova_soak_build.log 2>&1; then
    echo "FAIL: soak worker failed to build"
    tail -20 /tmp/nova_soak_build.log
    exit 1
fi

# Sampler: peak connection count across every worker.  The workers are
# identified by application_name, so the server's own background
# processes are not counted.
cat > "$SAMPLER" <<'PY'
import os, sys, time

import psycopg2

url, stop, out = sys.argv[1], sys.argv[2], sys.argv[3]
conn = psycopg2.connect(url)
conn.autocommit = True
cur = conn.cursor()
peak = 0
while not os.path.exists(stop):
    cur.execute(
        "SELECT count(*) FROM pg_stat_activity"
        " WHERE application_name LIKE 'nova_soak_%'"
    )
    peak = max(peak, cur.fetchone()[0])
    time.sleep(0.1)
with open(out, "w") as fh:
    fh.write(str(peak))
PY

echo "=== soak: $WORKERS workers x $ROUNDS rounds (pool max_size=$MAX) ==="
pixi run python "$SAMPLER" "$PG_URL" "$STOP_FILE" "$PEAK_FILE" &
SAMPLER_PID=$!

pids=()
for i in $(seq 0 $((WORKERS - 1))); do
    NOVA_TEST_PG_URL="$PG_URL" NOVA_SOAK_WORKER="w$i" \
    NOVA_SOAK_ROUNDS="$ROUNDS" NOVA_SOAK_MAX="$MAX" NOVA_SOAK_HOLD_S="$HOLD" \
        "$WORKER_BIN" >"/tmp/nova_soak_w$i.log" 2>&1 &
    pids+=($!)
done

fail=0
skipped=0
for i in "${!pids[@]}"; do
    if ! wait "${pids[$i]}"; then
        echo "FAIL: worker w$i exited non-zero"
        cat "/tmp/nova_soak_w$i.log"
        fail=1
    elif grep -q "SKIP:" "/tmp/nova_soak_w$i.log"; then
        skipped=1
        [ "$STRICT" -eq 0 ] || fail=1
        cat "/tmp/nova_soak_w$i.log"
    else
        tail -1 "/tmp/nova_soak_w$i.log"
    fi
done

touch "$STOP_FILE"
if ! wait "$SAMPLER_PID"; then
    echo "FAIL: sampler exited non-zero"
    fail=1
fi

if [ ! -s "$PEAK_FILE" ]; then
    echo "FAIL: sampler produced no peak reading"
    fail=1
else
    PEAK=$(cat "$PEAK_FILE")
    LIMIT=$((WORKERS * MAX))
    # Bounded on both sides.  Only checking "<= ceiling" would pass just as
    # happily on a run where the workers never reached it (an early version
    # read 5 against a ceiling of 16 -- the ceiling was honoured because it
    # was never approached).  The lower bound is one worker's worth of slack
    # for start-up skew: the hold is HOLD seconds wide, so a worker that
    # started late may still be warming up when another has released.
    FLOOR=$((LIMIT - MAX))
    echo "peak connections: $PEAK (expected $FLOOR-$LIMIT = $WORKERS workers x $MAX)"
    if [ "$PEAK" -gt "$LIMIT" ]; then
        echo "FAIL: the pools together opened $PEAK connections, past the $LIMIT ceiling"
        fail=1
    elif [ "$PEAK" -lt "$FLOOR" ]; then
        echo "FAIL: peak was only $PEAK, below $FLOOR -- the workers never reached"
        echo "     the ceiling, so this run says nothing about bounding it"
        fail=1
    fi
fi

echo ""
if [ "$skipped" -eq 1 ]; then
    [ "$fail" -eq 0 ] || exit "$fail"
    skip "soak contains skipped workers"
elif [ "$fail" -eq 0 ]; then
    echo "PASS: soak (long run + $WORKERS concurrent workers, connections bounded and reused)"
else
    echo "FAIL: see /tmp/nova_soak_w*.log"
fi
exit "$fail"
