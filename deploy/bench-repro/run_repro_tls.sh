#!/usr/bin/env bash
# ── Nova TLS concurrency benchmark (V2-18 evidence) ────────────────────────
# Runs the same harness app over plain HTTP and over TLS, on the same host,
# under the same wrk load, and prints the medians side by side.
#
# The point is not "TLS is slower" (nobody needs a benchmark for that). It
# is to find out *how much* the serial accept loop costs and where it stops
# scaling — the README used to say the TLS path was never measured.
#
# Usage:
#   bash deploy/bench-repro/run_repro_tls.sh          # full matrix
#   CONNS=100 bash deploy/bench-repro/run_repro_tls.sh
#   SWEEP=1 bash deploy/bench-repro/run_repro_tls.sh  # concurrency sweep only
#
# Prerequisites: wrk, openssl, and a built kernel (pixi run mojo build).

set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"

# bench_app.mojo (the plain-HTTP harness) hard-codes 8080 — it is a frozen
# third-party reproduction asset, so we match it instead of editing it.
PORT_HTTP="${PORT_HTTP:-8080}"
PORT_TLS="${PORT_TLS:-8443}"
THREADS="${THREADS:-8}"
CONNS="${CONNS:-400}"
DURATION="${DURATION:-10s}"
RUNS="${RUNS:-3}"
SWEEP="${SWEEP:-0}"

CERT=/tmp/nova_bench_tls_cert.pem
KEY=/tmp/nova_bench_tls_key.pem
BIN_PLAIN=/tmp/nova_bench_plain
BIN_TLS=/tmp/nova_bench_tls
LIBDIR="$ROOT/.pixi/envs/default/lib"

log() { echo "[bench-tls] $*"; }
die() { echo "[bench-tls] ERROR: $*" >&2; exit 1; }

command -v wrk >/dev/null 2>&1 || die "wrk not found (sudo apt-get install -y wrk)"
command -v openssl >/dev/null 2>&1 || die "openssl not found"

# ── 1. self-signed cert (throwaway, 1 day, CN=127.0.0.1) ───────────────────
if [ ! -f "$CERT" ] || [ ! -f "$KEY" ]; then
    log "generating throwaway self-signed cert"
    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$KEY" -out "$CERT" \
        -days 1 -subj "/CN=127.0.0.1" >/dev/null 2>&1 || die "cert generation"
fi

# ── 2. build both harness binaries ─────────────────────────────────────────
build() {
    local src="$1" out="$2"
    [ -x "$out" ] && return 0
    log "building $out"
    (cd "$ROOT" && pixi run mojo build -I src "$src" -o "$out" \
        -Xlinker -L"$LIBDIR" -Xlinker -lpython3.14 -Xlinker -lsqlite3) \
        >/dev/null 2>&1 || die "build failed: $src"
}
build "$DIR/bench_app.mojo" "$BIN_PLAIN"
build "$DIR/bench_app_tls.mojo" "$BIN_TLS"

# ── 3. helpers ─────────────────────────────────────────────────────────────
start_server() {  # <bin> <workers|0> <port>
    local bin="$1" workers="$2" port="$3" args=()
    if [ "$workers" -gt 0 ]; then args=(--workers "$workers"); fi
    log "starting $(basename "$bin") workers=$workers on :$port"
    setsid env LD_LIBRARY_PATH="$LIBDIR" \
        "$bin" "${args[@]}" >/tmp/nova_bench_server.log 2>&1 &
    SERVER_PGID=$!
    SERVER_BIN="$(basename "$bin")"
    # readiness
    for _ in $(seq 1 20); do
        if [ "$port" = "$PORT_TLS" ]; then
            curl -sfk -o /dev/null "https://127.0.0.1:$port/health" 2>/dev/null && return 0
        else
            curl -sf  -o /dev/null "http://127.0.0.1:$port/health"  2>/dev/null && return 0
        fi
        sleep 1
    done
    echo "--- server log ---"; tail -20 /tmp/nova_bench_server.log; echo "------------------"
    stop_server
    return 1
}

stop_server() {
    [ -z "${SERVER_PGID:-}" ] && return 0
    kill -TERM "-$SERVER_PGID" 2>/dev/null || true
    sleep 2
    kill -KILL "-$SERVER_PGID" 2>/dev/null || true
    # setsid re-parents the server, so the process-group signal is not
    # always enough; a name kill guarantees no server outlives its case
    # (a stale server sharing the port via SO_REUSEPORT would silently
    # steal connections from the next one).
    pkill -f "$SERVER_BIN" 2>/dev/null || true
    wait 2>/dev/null || true
    SERVER_PGID=""
}

median() {  # reads "Requests/sec: N" lines on stdin
    sort -g | awk '{a[NR]=$1} END { if (NR%2) printf "%d\n", a[(NR+1)/2]; else printf "%d\n", (a[NR/2]+a[NR/2+1])/2 }'
}

measure() {  # <url> -> prints median rps plus wrk's error line
    local url="$1" i out rps t
    local acc="" errs=""
    # wrk needs connections >= threads; the sweep goes down to c=1.
    t="$THREADS"; [ "$CONNS" -lt "$t" ] && t="$CONNS"; [ "$t" -lt 1 ] && t=1
    for i in $(seq 1 "$RUNS"); do
        out=$(wrk -t"$t" -c"$CONNS" -d"$DURATION" "$url" 2>&1)
        rps=$(echo "$out" | grep "Requests/sec:" | awk '{print $2}')
        [ -n "$rps" ] && acc="$acc$rps\n"
        errs=$(echo "$out" | grep -E "Socket errors|Non-2xx|Timeout" | tr '\n' ';' )
    done
    printf "%s" "$(printf "$acc" | sed '/^$/d' | median)"
    [ -n "$errs" ] && printf "   [%s]" "$errs"
    printf "\n"
}

run_case() {  # <label> <bin> <workers> <port> <scheme>
    local label="$1" bin="$2" workers="$3" port="$4" scheme="$5"
    if ! start_server "$bin" "$workers" "$port"; then
        printf "%-28s %s\n" "$label" "FAILED to start"
        return
    fi
    local url="$scheme://127.0.0.1:$port/"
    printf "%-28s %s\n" "$label" "$(measure "$url")"
    stop_server
    sleep 1
}

# ── 4. matrix ──────────────────────────────────────────────────────────────
echo
echo "=== Nova: plain HTTP vs TLS (wrk -t$THREADS -c$CONNS -d$DURATION, median of $RUNS) ==="
echo
printf "%-28s %s\n" "case" "requests/sec"
printf "%-28s %s\n" "----------------------------" "------------"
if [ "$SWEEP" = "0" ]; then
    run_case "plain  1 worker"  "$BIN_PLAIN" 1 "$PORT_HTTP" http
    run_case "plain  4 workers" "$BIN_PLAIN" 4 "$PORT_HTTP" http
    run_case "TLS    1 worker"  "$BIN_TLS"   1 "$PORT_TLS"  https
    run_case "TLS    4 workers" "$BIN_TLS"   4 "$PORT_TLS"  https
fi

# ── 5. concurrency sweep: where does the serial accept loop break? ──────────
echo
echo "=== concurrency sweep (median of $RUNS, -d$DURATION) ==="
echo
printf "%-10s %-22s %s\n" "conns" "plain 1 worker" "TLS 1 worker"
printf "%-10s %-22s %s\n" "----------" "----------------------" "------------"
for c in 1 10 50 100 400; do
    CONNS="$c"
    if ! start_server "$BIN_PLAIN" 1 "$PORT_HTTP"; then p="n/a"; else
        p="$(measure "http://127.0.0.1:$PORT_HTTP/")"; stop_server; sleep 1; fi
    if ! start_server "$BIN_TLS" 1 "$PORT_TLS"; then t="n/a"; else
        t="$(measure "https://127.0.0.1:$PORT_TLS/")"; stop_server; sleep 1; fi
    printf "%-10s %-22s %s\n" "$c" "$p" "$t"
done
CONNS="${CONNS_OVERRIDE:-$CONNS}"

echo
echo "Note: the client (wrk) pays for TLS too — with 8 threads on one host"
echo "the numbers are a *combined* client+server ceiling, not a server"
echo "ceiling. Read the sweep column, not the absolute value."
