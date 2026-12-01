#!/usr/bin/env bash
# ── Nova Framework Benchmark ─────────────────────────────────────────
# 5‑phase stress test: warm‑up → GET baseline → single POST → batch
# POST → GET all users.  Requires ``wrk`` (bundled LuaJIT).
# Target server: scripts/bench_app.mojo (self-contained users CRUD).
#
# Prerequisites::
#
#     sudo apt-get install -y wrk   # Debian/Ubuntu
#     brew install wrk               # macOS
#
# Usage::
#
#     bash scripts/benchmark.sh
#     THREADS=16 DURATION=30s bash scripts/benchmark.sh

set -euo pipefail

# ── Configuration ───────────────────────────────────────────────

THREADS="${THREADS:-8}"
CONNS="${CONNS:-64}"
DURATION="${DURATION:-10s}"
BASE_URL="${BASE_URL:-http://127.0.0.1:8080}"
BATCH_SIZE="${BATCH_SIZE:-50}"

# ── Sanity checks ───────────────────────────────────────────────

if ! command -v wrk &>/dev/null; then
    echo "[ERROR] wrk not found. Install it:"
    echo "  sudo apt-get install -y wrk   # Debian/Ubuntu"
    echo "  brew install wrk               # macOS"
    exit 1
fi

if ! curl -s -o /dev/null -w "%{http_code}" \
    -H "Authorization: Bearer nova-secret-token" \
    "${BASE_URL}/" | grep -q '200'; then
    echo "[ERROR] Nova server not reachable at ${BASE_URL}"
    echo "  Start the benchmark target first (scripts/bench_app.mojo):"
    echo "    pixi run mojo build -I src scripts/bench_app.mojo -o /tmp/nova_bench \"
    echo "      -Xlinker -L.pixi/envs/default/lib -Xlinker -lpython3.14 \"
    echo "      -Xlinker -lsqlite3"
    echo "    LD_LIBRARY_PATH=.pixi/envs/default/lib /tmp/nova_bench"
    exit 1
fi

echo "============================================"
echo "  Nova Framework Benchmark"
echo "============================================"
echo "  Target:      ${BASE_URL}"
echo "  Threads:     ${THREADS}"
echo "  Connections: ${CONNS}"
echo "  Duration:    ${DURATION}"
echo "  Batch size:  ${BATCH_SIZE}"
echo "============================================"
echo ""

# ── Phase 1: Warm‑up ───────────────────────────────────────────

echo "[1/5] Warming up..."

TMP_WARM_SCRIPT=$(mktemp)
cat > "${TMP_WARM_SCRIPT}" <<'LUAEOF'
wrk.headers["Authorization"] = "Bearer nova-secret-token"
LUAEOF

wrk -t2 -c4 -d2s --latency \
    -s "${TMP_WARM_SCRIPT}" \
    "${BASE_URL}/" > /dev/null 2>&1 || true
rm -f "${TMP_WARM_SCRIPT}"
echo "       Done."
echo ""

# ── Phase 2: GET health‑check (read‑only baseline) ──────────────

echo "[2/5] GET / (read‑only baseline)"

TMP_GET_SCRIPT=$(mktemp)
cat > "${TMP_GET_SCRIPT}" <<'LUAEOF'
wrk.headers["Authorization"] = "Bearer nova-secret-token"
LUAEOF

wrk -t"${THREADS}" -c"${CONNS}" -d"${DURATION}" --latency \
    -s "${TMP_GET_SCRIPT}" \
    "${BASE_URL}/"
rm -f "${TMP_GET_SCRIPT}"
echo ""

# ── Phase 3: POST /api/v1/users (single insert) ─────────────────

echo "[3/5] POST /api/v1/users (single INSERT per request)"

TMP_SINGLE_SCRIPT=$(mktemp)
cat > "${TMP_SINGLE_SCRIPT}" <<'LUAEOF'
wrk.method = "POST"
wrk.body   = '{"name":"bench1","email":"bench1@bench.local"}'
wrk.headers["Content-Type"] = "application/json"
wrk.headers["Authorization"] = "Bearer nova-secret-token"
LUAEOF

wrk -t"${THREADS}" -c"${CONNS}" -d"${DURATION}" --latency \
    -s "${TMP_SINGLE_SCRIPT}" \
    "${BASE_URL}/api/v1/users"
rm -f "${TMP_SINGLE_SCRIPT}"
echo ""

# ── Phase 4: POST /api/v1/users/batch (executemany) ─────────────

echo "[4/5] POST /api/v1/users/batch (batch INSERT, $BATCH_SIZE users/req)"

# Generate Lua script that builds the batch JSON body at init time.
# Uses Lua [=[ ... ]=] block-string which tolerates embedded "]" inside,
# avoiding the heredoc quoting bug where JSON "]" breaks Lua [[...]] syntax.
TMP_BATCH_SCRIPT=$(mktemp)
python3 -c '
import json, sys
batch_size = int(sys.argv[1])
script_path = sys.argv[2]
batch = [{"name": f"batch_{i}", "role": "viewer"} for i in range(batch_size)]
payload = json.dumps(batch)
script = f"""wrk.method = "POST"
wrk.body   = [=[{payload}]=]
wrk.headers["Content-Type"] = "application/json"
wrk.headers["Authorization"] = "Bearer nova-secret-token"
"""
with open(script_path, "w") as f:
    f.write(script)
' "${BATCH_SIZE}" "${TMP_BATCH_SCRIPT}"

wrk -t"${THREADS}" -c"${CONNS}" -d"${DURATION}" --latency \
    -s "${TMP_BATCH_SCRIPT}" \
    "${BASE_URL}/api/v1/users/batch"
rm -f "${TMP_BATCH_SCRIPT}"
echo ""

# ── Phase 5: GET /api/v1/users (read‑back) ─────────────────────

echo "[5/5] GET /api/v1/users (read all users after inserts)"

TMP_GET2_SCRIPT=$(mktemp)
cat > "${TMP_GET2_SCRIPT}" <<'LUAEOF'
wrk.headers["Authorization"] = "Bearer nova-secret-token"
LUAEOF

wrk -t"${THREADS}" -c"${CONNS}" -d"${DURATION}" --latency \
    -s "${TMP_GET2_SCRIPT}" \
    "${BASE_URL}/api/v1/users"
rm -f "${TMP_GET2_SCRIPT}"
echo ""

# ── Summary ─────────────────────────────────────────────────────

echo "============================================"
echo "  Benchmark Complete"
echo "============================================"
echo ""
echo "  Phase 2 (GET /)          — raw framework throughput ceiling"
echo "  Phase 3 (single POST)    — SQLite single‑writer bottleneck"
echo "  Phase 4 (batch POST)     — executemany batching efficiency"
echo "  Phase 5 (GET /users)     — Python‑side JSON conversion perf"
echo ""
echo "  Tips for interpretation:"
echo "  - Phase 4 >> Phase 3   → batch INSERT reduces lock contention"
echo "  - Requests/sec > 5000   → production‑ready single‑node"
echo "  - p99 latency < 50ms    → excellent tail behaviour"
echo ""
echo "  Tune further:"
echo "    THREADS=16 CONNS=128 BATCH_SIZE=100 DURATION=30s bash scripts/benchmark.sh"
echo ""
