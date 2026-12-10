#!/usr/bin/env bash
# Reproducible Nova / FastAPI / Flask comparison benchmark.
# Same two routes, no middleware and no database; measures framework overhead.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DIR="$ROOT/benchmarks/comparison"
OUT="${OUT_DIR:-$DIR/results/$(date +%F)}"
VENV="${BENCH_VENV:-$DIR/.venv}"
BUILD_DIR="${BUILD_DIR:-$DIR/.build}"
THREADS="${THREADS:-8}"
CONNS="${CONNS:-64}"
DURATION="${DURATION:-10s}"
WARMUP="${WARMUP:-2s}"

for tool in wrk curl python3; do
    command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 1; }
done

mkdir -p "$OUT" "$BUILD_DIR"

# Pinned Python sidecar stack; versions are recorded in python-packages.txt.
if [ ! -x "$VENV/bin/python" ]; then
    python3 -m venv "$VENV"
fi
HTTP_PROXY="" HTTPS_PROXY="" http_proxy="" https_proxy="" ALL_PROXY="" all_proxy="" \
    "$VENV/bin/python" -m pip install --quiet \
    fastapi==0.166.0 uvicorn==0.56.0 Flask==3.1.3 waitress==3.0.2
"$VENV/bin/python" -m pip freeze > "$OUT/python-packages.txt"

ENV="$ROOT/.pixi/envs/default"
LINK=(-Xlinker -L"$ENV/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3)
echo "--- Building Nova comparison app ---"
pixi run mojo build -I "$DIR" -I "$ROOT/src" \
    "$DIR/nova_app.mojo" -o "$BUILD_DIR/nova_api" "${LINK[@]}"

cat > "$OUT/wrk.lua" <<'LUAEOF'
done = function(summary, latency, requests)
  io.write(string.format("P99_MS: %.3f\n", latency:percentile(99) / 1000))
  io.write(string.format("MEAN_MS: %.3f\n", latency.mean / 1000))
end
LUAEOF

SERVER_PID=""
cleanup() {
    if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

start_server() {
    local name="$1" port="$2"
    shift 2
    if curl -fsS "http://127.0.0.1:$port/health" >/dev/null 2>&1; then
        echo "port $port already answers /health; refusing to benchmark a stale server" >&2
        exit 1
    fi
    local start_ns end_ns i
    start_ns="$(date +%s%N)"
    "$@" > "$OUT/$name.server.log" 2>&1 &
    SERVER_PID=$!
    for i in $(seq 1 300); do
        if curl -fsS "http://127.0.0.1:$port/health" >/dev/null 2>&1; then
            end_ns="$(date +%s%N)"
            echo $(( (end_ns - start_ns) / 1000000 )) > "$OUT/$name.cold_ms"
            return 0
        fi
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            echo "$name server exited before answering /health" >&2
            tail -20 "$OUT/$name.server.log" >&2
            exit 1
        fi
        sleep 0.1
    done
    echo "$name did not answer /health in 30s" >&2
    exit 1
}

benchmark() {
    local name="$1" port="$2"
    echo "--- $name: warm-up ---"
    wrk -t"$THREADS" -c4 -d"$WARMUP" -s "$OUT/wrk.lua" \
        "http://127.0.0.1:$port/health" >/dev/null 2>&1 || true
    echo "--- $name: measured ---"
    wrk -t"$THREADS" -c"$CONNS" -d"$DURATION" -s "$OUT/wrk.lua" \
        "http://127.0.0.1:$port/health" > "$OUT/$name.wrk.txt" 2>&1
    grep -E "Requests/sec|P99_MS|MEAN_MS" "$OUT/$name.wrk.txt"
}

start_server "nova" 8090 env \
    LD_LIBRARY_PATH="$ENV/lib:${LD_LIBRARY_PATH:-}" \
    MODULAR_HOME="$ENV/share/max" \
    PYTHONHOME="$ENV" \
    MOJO_PYTHON_LIBRARY="$ENV/lib/libpython3.14.so" \
    "$BUILD_DIR/nova_api"
benchmark "nova" 8090
cleanup; SERVER_PID=""

start_server "fastapi" 8091 "$VENV/bin/python" -m uvicorn \
    fastapi_app:app --app-dir "$DIR" --host 127.0.0.1 --port 8091 \
    --workers 1 --no-access-log --log-level warning
benchmark "fastapi" 8091
cleanup; SERVER_PID=""

start_server "flask" 8092 bash -c \
    "cd '$DIR' && exec '$VENV/bin/waitress-serve' --host=127.0.0.1 --port=8092 --threads=1 flask_app:app"
benchmark "flask" 8092
cleanup; SERVER_PID=""

python3 "$DIR/parse_results.py" "$OUT" > "$OUT/results.json"
echo "PASS: raw logs + results.json written to $OUT"
cat "$OUT/results.json"
