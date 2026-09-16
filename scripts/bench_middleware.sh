#!/usr/bin/env bash
# ── Nova middleware-path benchmark ─────────────────────────────────
# Throughput and latency of the default request path with two middleware
# mounted, driven against a real socket.
#
# Every request carries an Origin header so the CORS middleware actually
# runs instead of passing through. Without it, CORS returns on the first
# branch and the numbers describe nothing.
#
#     pixi run bash scripts/bench_middleware.sh
#     DURATION=20s CONNS=8 pixi run bash scripts/bench_middleware.sh
#
set -euo pipefail

THREADS="${THREADS:-2}"
CONNS="${CONNS:-8}"
DURATION="${DURATION:-10s}"
PORT="${PORT:-8098}"

BIN=/tmp/nova_bench_middleware

echo "building benchmark server…"
pixi run mojo build -I src -o "$BIN" scripts/bench_middleware.mojo

"$BIN" &
SERVER_PID=$!
trap 'kill $SERVER_PID 2>/dev/null || true' EXIT

# Wait for the listener rather than sleeping a fixed amount.
for _ in $(seq 1 100); do
    if python3 -c "
import socket,sys
s=socket.socket()
s.settimeout(0.2)
sys.exit(0 if s.connect_ex(('127.0.0.1',$PORT))==0 else 1)
" 2>/dev/null; then
        break
    fi
    sleep 0.2
done

echo "running wrk for $DURATION ($THREADS threads, $CONNS connections)…"
wrk -t"$THREADS" -c"$CONNS" -d"$DURATION" \
    -H "Origin: https://example.com" \
    "http://127.0.0.1:$PORT/ping"
