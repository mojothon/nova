#!/usr/bin/env bash
# ── Nova reproducible benchmark runner (third-party verification) ─────────
# Builds the nova-bench image (published packages only), serves the harness
# app, and runs the canonical wrk load three times, reporting the median
# requests/sec. Use this to independently reproduce Nova's published numbers
# on your own hardware.
#
# Prerequisites: docker (daemon running, outbound network for first build),
# wrk. Linux x86_64 host recommended (SO_REUSEPORT multi-worker target).
#
# Usage:
#   bash deploy/bench-repro/run_repro.sh                # default: 4 workers
#   NOVA_WORKERS=1 bash deploy/bench-repro/run_repro.sh # single worker
#   THREADS=4 CONNS=100 DURATION=10s NOVA_WORKERS=4 \
#       bash deploy/bench-repro/run_repro.sh            # custom load

set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${IMAGE:-nova-bench}"
CONTAINER="${CONTAINER:-nova-bench-repro}"
PORT="${PORT:-8080}"
NOVA_WORKERS="${NOVA_WORKERS:-4}"
THREADS="${THREADS:-8}"
CONNS="${CONNS:-400}"
DURATION="${DURATION:-10s}"
RUNS="${RUNS:-3}"

log() { echo "[bench-repro] $*"; }

if ! command -v docker >/dev/null 2>&1; then log "docker not found"; exit 1; fi
if ! command -v wrk   >/dev/null 2>&1; then log "wrk not found (sudo apt-get install -y wrk)"; exit 1; fi

cleanup() {
    log "stopping container ${CONTAINER}"
    docker rm -f "${CONTAINER}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# 1. Build image
log "building image ${IMAGE} (first build downloads mojo+nova, can take ~10 min)"
docker build -t "${IMAGE}" "${DIR}"

# 2. Serve the harness (host network so SO_REUSEPORT sees all host cores)
if curl -sf -o /dev/null "http://127.0.0.1:${PORT}/health" 2>/dev/null; then
    log "ERROR: something already listens on 127.0.0.1:${PORT} — stop it first"; exit 1
fi
log "starting container with NOVA_WORKERS=${NOVA_WORKERS}"
docker run --rm -d --name "${CONTAINER}" --network host \
    -e NOVA_WORKERS="${NOVA_WORKERS}" "${IMAGE}" >/dev/null

# 3. Wait for readiness
log "waiting for /health on port ${PORT}"
for _ in $(seq 1 60); do
    if curl -sf -o /dev/null "http://127.0.0.1:${PORT}/health" 2>/dev/null; then
        break
    fi
    sleep 2
done
if ! curl -sf -o /dev/null "http://127.0.0.1:${PORT}/health"; then
    log "server did not become ready (docker logs ${CONTAINER})"; exit 1
fi

# 4. Load: three runs, report the median of requests/sec
log "running wrk -t${THREADS} -c${CONNS} -d${DURATION}  x${RUNS}"
QPS=()
for i in $(seq 1 "${RUNS}"); do
    v="$(wrk -t"${THREADS}" -c"${CONNS}" -d"${DURATION}" \
        "http://127.0.0.1:${PORT}/" 2>/dev/null \
        | awk '/Requests\/sec/ {gsub(",", "", $2); print $2}')"
    QPS+=("${v}")
    log "run ${i}: ${v} requests/sec"
done

# median (sort numerically)
IFS=$'\n' SORTED=($(printf '%s\n' "${QPS[@]}" | sort -n))
N=${#SORTED[@]}
if (( N % 2 == 1 )); then
    MED="${SORTED[$((N/2))]}"
else
    MED=$(awk -v a="${SORTED[$((N/2-1))]}" -v b="${SORTED[$((N/2))]}" \
        'BEGIN { printf "%.0f", (a+b)/2 }')
fi

echo ""
echo "=========================================================="
echo "  Nova reproducible benchmark result"
echo "=========================================================="
echo "  workers      : ${NOVA_WORKERS}"
echo "  load         : wrk -t${THREADS} -c${CONNS} -d${DURATION}"
echo "  runs         : ${RUNS}"
echo "  median       : ${MED} requests/sec"
echo "  host         : $(uname -m) / $(nproc) logical CPUs"
echo "  image        : ${IMAGE} (published nova package, version in image)"
echo "=========================================================="
echo ""
echo "Compare against the reference range in deploy/bench-repro/README.md"
echo "(same-machine/relative validation — absolute numbers are not portable"
echo "across hardware)."
