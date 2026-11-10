#!/usr/bin/env bash
# Startup-latency / memory baseline for a minimal Nova app.
#
# The number this tracks is *framework overhead*: how long from exec()
# until the first request is answered, and how much RSS the idle server
# holds.  It is deliberately not a gate — machines differ — but a
# regression (e.g. an import pulling Python in at boot) shows up as a
# several-x jump, far above run-to-run noise.
#
# Usage:  bash scripts/bench_startup.sh [runs]   (default 5)
# Output: per-run table + median summary.  Exit 0 always; the numbers
# are for humans/CI logs, not pass/fail.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
export LD_LIBRARY_PATH="$ROOT/.pixi/envs/default/lib:${LD_LIBRARY_PATH:-}"

RUNS="${1:-5}"
PORT=8213
BIN=/tmp/nova_bench_server

echo "== compiling bench_server =="
timeout 900 pixi run mojo build -I src tests/bench_server.mojo -o "$BIN" \
    -Xlinker -L.pixi/envs/default/lib -Xlinker -lpython3.14 -Xlinker -lsqlite3

probe() {  # until first successful answer; prints elapsed ms or -1
    local t0=$1
    local deadline=$((SECONDS + 15))
    while [ $SECONDS -lt $deadline ]; do
        if curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then
            echo $(( ($(date +%s%N) - t0) / 1000000 ))
            return 0
        fi
        sleep 0.02
    done
    echo -1
}

times=()
rsss=()
for i in $(seq 1 "$RUNS"); do
    t0=$(date +%s%N)
    "$BIN" >/dev/null 2>&1 &
    pid=$!
    ms=$(probe "$t0")
    rss=$(awk '/VmRSS/{print $2}' "/proc/$pid/status" 2>/dev/null || echo 0)
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    # give the port a beat to close cleanly between runs
    sleep 0.3
    times+=("$ms")
    rsss+=("$rss")
    printf "run %d: first-answer %s ms, RSS %s kB\n" "$i" "$ms" "$rss"
done

median() {  # simple median over the collected numbers
    printf '%s\n' "$@" | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}'
}
peak() {
    printf '%s\n' "$@" | sort -n | tail -1
}

mt=$(median "${times[@]}")
mr=$(median "${rsss[@]}")
pr=$(peak "${rsss[@]}")
echo
echo "== baseline (median of $RUNS) =="
echo "startup->first-answer: ${mt} ms"
echo "idle RSS (median/peak): ${mr} / ${pr} kB"
