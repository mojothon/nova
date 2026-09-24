#!/usr/bin/env bash
# ── Nova TLS dispatch benchmark: three lanes, one server binary ──────
# What is the accept loop worth, and what does letting an ordinary route
# off it actually buy?
#
#   serial  ordinary route, serial loop      (what everyone had before 3.3.0)
#   python  ordinary route, connection threads take the GIL (4.1.0 opt-in)
#   raw     raw route off the loop           (3.3.0, no GIL involved)
#
# Same route shape and same response body in all three, so the QPS
# difference is the dispatch. Requires `wrk`. Run inside the pixi env::
#
#     pixi run bash scripts/bench_tls_lane.sh
#     CONNS=400 pixi run bash scripts/bench_tls_lane.sh
#
# WORKERS=N runs N server processes on the same port and measures their
# sum — the process-model half of V2-18. The children carry NOVA_WORKER
# because that is what makes N copies share one socket (Nova.run turns
# SO_REUSEPORT on for them); before 4.2.0 only an app that passed
# reuse_port itself could do this at all.
#
#     WORKERS=4 pixi run bash scripts/bench_tls_lane.sh
#
set -uo pipefail

THREADS="${THREADS:-4}"
WORKERS="${WORKERS:-1}"
CONNS="${CONNS:-100}"
DURATION="${DURATION:-10s}"
PORT="${PORT:-18451}"
BIN="${BIN:-/tmp/bench_tls_lane}"
OUT="${OUT:-/tmp/bench_tls_lane_results}"
CERT="${CERT:-/tmp/nova_tls_cert.pem}"
KEY="${KEY:-/tmp/nova_tls_key.pem}"
SRC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

mkdir -p "$OUT"

if ! command -v wrk >/dev/null 2>&1; then
    echo "[ERROR] wrk not found (apt-get install wrk)" >&2
    exit 1
fi

# Self-signed RSA-2048, one day: the handshake is a real full handshake,
# never a resumed session.
if [ ! -f "$CERT" ] || [ ! -f "$KEY" ]; then
    openssl req -x509 -newkey rsa:2048 -nodes -keyout "$KEY" -out "$CERT" \
        -days 1 -subj "/CN=127.0.0.1" >/dev/null 2>&1
fi

if [ -x "$BIN" ] && [ ! "$SRC_ROOT/scripts/bench_tls_lane.mojo" -nt "$BIN" ]; then
    echo "Reusing built bench server -> $BIN"
else
    echo "Building bench server -> $BIN"
    (cd "$SRC_ROOT" && mojo build -I src \
        -Xlinker -L"${SRC_ROOT}/.pixi/envs/default/lib" \
        -Xlinker -lpython3.14 \
        -Xlinker -lsqlite3 \
        scripts/bench_tls_lane.mojo -o "$BIN")
fi

export LD_LIBRARY_PATH="${SRC_ROOT}/.pixi/envs/default/lib"

rps_from() { awk '/Requests\/sec:/{print $2; exit}' "$1"; }
p99_from() { awk '/Latency Distribution/{f=1} f && /99%/{print $2; exit}' "$1"; }

# Match the binary path, never "bench_tls_lane": that substring is also in
# this script's own command line, and pkill -f would kill the driver.
teardown() { pkill -f -- "$BIN" >/dev/null 2>&1 || true; sleep 0.5; }
trap teardown EXIT

echo ""
echo "  threads=$THREADS workers=$WORKERS conns=$CONNS duration=$DURATION port=$PORT"
echo ""
printf '| %-8s | %7s | %14s | %12s |\n' "lane" "workers" "req/s" "p99"
printf '| %-8s | %7s | %14s | %12s |\n' "--------" "-------" "--------------" "------------"

for mode in serial python raw; do
    : >"${OUT}/${mode}.server.log"
    pids=()
    for _ in $(seq 1 "$WORKERS"); do
        # The mark is only needed when someone else owns the port, but
        # it is harmless alone and keeps one code path for every lane.
        NOVA_WORKER=1 BENCH_MODE="$mode" "$BIN" \
            >>"${OUT}/${mode}.server.log" 2>&1 &
        pids+=($!)
    done
    pid=${pids[0]}
    ok=0
    for _ in $(seq 1 60); do
        if curl -sf -k -o /dev/null "https://127.0.0.1:${PORT}/hit"; then
            ok=1
            break
        fi
        sleep 0.2
    done
    if [ "$ok" != "1" ]; then
        echo "| $mode | $WORKERS | (never ready — see ${OUT}/${mode}.server.log) | |"
        for p in "${pids[@]}"; do
            kill "$p" 2>/dev/null
            wait "$p" 2>/dev/null
        done
        continue
    fi
    wrk -t"$THREADS" -c"$CONNS" -d"$DURATION" --latency \
        "https://127.0.0.1:${PORT}/hit" >"${OUT}/${mode}.wrk.txt" 2>&1
    printf '| %-8s | %7s | %14s | %12s |\n' "$mode" "$WORKERS" \
        "$(rps_from "${OUT}/${mode}.wrk.txt")" \
        "$(p99_from "${OUT}/${mode}.wrk.txt")"
    for p in "${pids[@]}"; do
        kill "$p" 2>/dev/null
        wait "$p" 2>/dev/null
    done
done

echo ""
echo "  Raw wrk output: $OUT/"
echo "  Check ${OUT}/*.wrk.txt for 'Socket errors' before quoting a number."
echo ""
