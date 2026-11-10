#!/usr/bin/env bash
# Memory-pressure baseline: does RSS stay flat while serving big bodies?
#
# A streaming file server must not accumulate memory across requests —
# each response should reuse its buffers, so RSS at request 100 equals
# RSS at request 1 (plus allocator slack).  A leak (or a full-file
# materialise that used to be a stream) shows up as RSS climbing with
# request count.
#
# Method: serve a 64 MiB file, hammer it with alternating full GETs and
# ranged GETs, sample VmRSS/VmHWM every 10 requests, report the drift.
#
# Usage:  bash scripts/bench_memory.sh [requests]   (default 60)
# Output: RSS samples + verdict lines.  Exit 0 always (record, not gate).

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
export LD_LIBRARY_PATH="$ROOT/.pixi/envs/default/lib:${LD_LIBRARY_PATH:-}"

REQS="${1:-60}"
PORT=8214
URL="http://127.0.0.1:$PORT/static/big.bin"
BIN=/tmp/nova_bench_static_server
FILE=/tmp/nova_bench_static/big.bin

mkdir -p /tmp/nova_bench_static
if [ ! -f "$FILE" ] || [ "$(stat -c%s "$FILE")" -ne 67108864 ]; then
    echo "== writing 64 MiB test file =="
    dd if=/dev/urandom of="$FILE" bs=1M count=64 status=none
fi

echo "== compiling bench_static_server =="
timeout 900 pixi run mojo build -I src tests/bench_static_server.mojo -o "$BIN" \
    -Xlinker -L.pixi/envs/default/lib -Xlinker -lpython3.14 -Xlinker -lsqlite3

"$BIN" >/dev/null 2>&1 &
pid=$!
trap 'kill $pid 2>/dev/null || true' EXIT

until curl -fsS -o /dev/null "$URL" 2>/dev/null; do sleep 0.05; done

samples=()
hwm0=$(awk '/VmHWM/{print $2}' "/proc/$pid/status")
rss0=$(awk '/VmRSS/{print $2}' "/proc/$pid/status")
echo "after warmup:  RSS ${rss0} kB  HWM ${hwm0} kB"
echo "(the first ~20 requests grow RSS to the allocator steady state —"
echo " glibc keeps freed big buffers in its arenas; the leak signal is"
echo " drift AFTER that plateau, so the verdict compares late samples)"

for i in $(seq 1 "$REQS"); do
    if [ $((i % 2)) -eq 0 ]; then
        # full 64 MiB download (discarded)
        curl -fsS -o /dev/null "$URL"
    else
        # a 4 MiB slice out of the middle
        curl -fsS -o /dev/null -r 31457280-35651583 "$URL"
    fi
    if [ $((i % 10)) -eq 0 ]; then
        rss=$(awk '/VmRSS/{print $2}' "/proc/$pid/status")
        hwm=$(awk '/VmHWM/{print $2}' "/proc/$pid/status")
        samples+=("$i:$rss")
        printf "after %3d requests: RSS %s kB  HWM %s kB\n" "$i" "$rss" "$hwm"
    fi
done

rss1=$(awk '/VmRSS/{print $2}' "/proc/$pid/status")
hwm1=$(awk '/VmHWM/{print $2}' "/proc/$pid/status")
# late drift: last half of the run, past the allocator plateau
mid=$(( (REQS / 2 / 10) * 10 ))
rss_mid=$(printf '%s\n' "${samples[@]}" | awk -F: -v m="$mid" '$1==m{print $2}')
rss_mid=${rss_mid:-$rss0}
drift=$(( rss1 - rss_mid ))
echo
echo "== verdict =="
echo "steady-state RSS: ~${rss1} kB (warmup ${rss0} kB)"
echo "late drift (last half of run): ${drift} kB"
echo "peak RSS (HWM): ${hwm1} kB"
if [ "$drift" -lt 2048 ]; then
    echo "flat: buffers are reused, no accumulation"
else
    echo "CLIMBING: >2 MiB late drift — check for full-body materialise or leak"
fi
