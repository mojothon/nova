#!/bin/bash
# Nova multi-worker launcher — master mode with crash-restart supervision.
#
# Usage:
#   ./start_workers.sh [N]        # N workers (default: 4, capped at CPU count)
#   NOVA_BIN=/path/to/nova ./start_workers.sh
#
# The master process supervises all workers: a crashed worker is detected
# via poll() and respawned automatically. Stop with Ctrl+C (graceful
# shutdown: SIGTERM → 10s wait → SIGKILL).
#
# Requires a pre-built binary:  pixi run mojo build -I src src/main.mojo

set -euo pipefail

BIN="${NOVA_BIN:-./nova}"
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
  echo "  pixi run mojo build -I src src/main.mojo -o $BIN" >&2
  exit 1
fi

echo "Starting Nova master with $WORKERS workers on $HOST:$PORT..."
echo "Binary: $BIN"
exec "$BIN" --workers "$WORKERS"
