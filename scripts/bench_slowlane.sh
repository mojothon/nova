#!/usr/bin/env bash
# ── Nova slow-endpoint benchmark ──────────────────────────────────
# What does a slow endpoint do to a fast endpoint on the same server?
#
# `/slow` (60 ms of pure-Mojo spin) is driven at a fixed concurrency
# while `/fast` is measured.  Inline, the fast path queues behind the
# slow one and its p99 degrades to slow_ms * concurrency; with the
# offload lane the reactor hands `/slow` to a worker pthread and the
# fast path stays in the microseconds.
#
# Requires `wrk`.  Run inside the pixi environment::
#
#     pixi run bash scripts/bench_slowlane.sh
#     DURATION=20s CONNS=8 pixi run bash scripts/bench_slowlane.sh
#
set -euo pipefail

THREADS="${THREADS:-2}"
CONNS="${CONNS:-4}"
DURATION="${DURATION:-10s}"
PORT="${PORT:-8099}"
BIN="${BIN:-/tmp/bench_slowlane}"
CASES="${CASES:-inline offload}"
WORKERS_LIST="${WORKERS_LIST:-1 4}"
OUT="${OUT:-/tmp/bench_slowlane_results}"
SRC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

mkdir -p "$OUT"

if ! command -v wrk >/dev/null 2>&1; then
    echo "[ERROR] wrk not found (apt-get install wrk)" >&2
    exit 1
fi

if [ -x "$BIN" ] && [ ! "$SRC_ROOT/scripts/bench_slowlane.mojo" -nt "$BIN" ]; then
    echo "Reusing built bench server -> $BIN"
else
    echo "Building bench server -> $BIN"
# Link libpython explicitly: `pixi run`'s CONDA_PREFIX points at the
# anaconda3 base, so the linker cannot find the env's libpython on its
# own (same reason the release build passes these flags).
(cd "$SRC_ROOT" && mojo build -I src \
    -Xlinker -L"${SRC_ROOT}/.pixi/envs/default/lib" \
    -Xlinker -lpython3.14 \
    scripts/bench_slowlane.mojo -o "$BIN")
fi

p99_from() { awk '/Latency Distribution/{f=1} f && /99%/{print $2; exit}' "$1"; }
rps_from() { awk '/Requests\/sec:/{print $2; exit}' "$1"; }

# Match the binary path, never "bench_slowlane": that substring is also
# in this script's own command line, and pkill -f would kill the driver.
teardown() { pkill -f -- "$BIN" >/dev/null 2>&1 || true; sleep 0.5; }
trap teardown EXIT

wait_ready() {
    for _ in $(seq 1 60); do
        if curl -sf -o /dev/null "http://127.0.0.1:${PORT}/fast"; then return 0; fi
        sleep 0.2
    done
    echo "[ERROR] server never became ready (${OUT}/$1.server.log)" >&2
    return 1
}

run_case() {
    local mode="$1" workers="$2" tag="$3"
    if [ "$mode" = "offload" ]; then
        export BENCH_OFFLOAD=1
    else
        export BENCH_OFFLOAD=0
    fi

    if [ "$workers" = "1" ]; then
        "$BIN" >"${OUT}/${tag}.server.log" 2>&1 &
    else
        "$BIN" --workers "$workers" >"${OUT}/${tag}.server.log" 2>&1 &
    fi
    wait_ready "$tag"

    # Slow load in the background, fast path measured in the foreground:
    # both hit the same server for the whole duration, which is exactly
    # the head-of-line blocking we are quantifying.
    wrk -t"$THREADS" -c"$CONNS" -d"$DURATION" --latency \
        "http://127.0.0.1:${PORT}/slow" >"${OUT}/${tag}.slow.txt" 2>&1 &
    local slow_pid=$!
    wrk -t"$THREADS" -c"$CONNS" -d"$DURATION" --latency \
        "http://127.0.0.1:${PORT}/fast" >"${OUT}/${tag}.fast.txt" 2>&1
    wait "$slow_pid" || true
    teardown

    printf '| %-8s | %7s | %14s | %12s | %14s |\n' \
        "$mode" "$workers" \
        "$(rps_from "${OUT}/${tag}.fast.txt")" \
        "$(p99_from "${OUT}/${tag}.fast.txt")" \
        "$(rps_from "${OUT}/${tag}.slow.txt")"
}

echo ""
echo "  threads=$THREADS conns=$CONNS duration=$DURATION port=$PORT"
echo ""
printf '| %-8s | %7s | %14s | %12s | %14s |\n' \
    "mode" "workers" "fast req/s" "fast p99" "slow req/s"
printf '| %-8s | %7s | %14s | %12s | %14s |\n' \
    "--------" "-------" "--------------" "------------" "--------------"

for mode in $CASES; do
    for workers in $WORKERS_LIST; do
        run_case "$mode" "$workers" "${mode}-w${workers}"
    done
done

echo ""
echo "  Raw wrk output: $OUT/"
echo "  Inline:  fast p99 ~= 60ms x conns (queued behind /slow)."
echo "  Offload: fast p99 stays in the microsecond range."
echo ""
