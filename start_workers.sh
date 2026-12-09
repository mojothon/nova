#!/bin/bash
# Nova multi-worker launcher — master mode with crash-restart supervision.
#
# Usage:
#   ./start_workers.sh [N]        # N workers (default: 4, capped at CPU count)
#   NOVA_BIN=/path/to/nova-dev ./start_workers.sh
#
# The master process supervises all workers: a crashed worker is detected
# via poll() and respawned automatically. Stop with Ctrl+C (graceful
# shutdown: SIGTERM → 10s wait → SIGKILL).
#
# Requires a pre-built binary (the demo pulls PyGIL/sqlite symbols):
#   pixi run mojo build -I src src/main.mojo -o nova-dev \
#     -Xlinker -L"$PWD/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3

set -euo pipefail

BIN="${NOVA_BIN:-./nova-dev}"
WORKERS="${1:-4}"
HOST="127.0.0.1"
PORT="8080"

# Cap workers at physical CPU count
CORES=$(nproc)
if [ "$WORKERS" -gt "$CORES" ]; then
  echo "Warning: requested $WORKERS workers but only $CORES CPUs — capping at $CORES" >&2
  WORKERS="$CORES"
fi

if [ ! -x "$BIN" ]; then
  echo "Error: binary '$BIN' not found. Build it first:" >&2
  echo "  pixi run mojo build -I src src/main.mojo -o $BIN -Xlinker -L\"\$PWD/.pixi/envs/default/lib\" -Xlinker -lpython3.14 -Xlinker -lsqlite3" >&2
  exit 1
fi

echo "Starting Nova master with $WORKERS workers on $HOST:$PORT..."
echo "Binary: $BIN"
exec "$BIN" --workers "$WORKERS"
