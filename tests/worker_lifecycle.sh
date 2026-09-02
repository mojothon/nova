#!/usr/bin/env bash
# Worker process lifecycle e2e (kill -9 -> auto-restart; SIGTERM -> drain).
#
# The Master mode of nova (src/main.mojo --workers N) uses Python interop
# (subprocess, time, os), so the compiled server needs its pixi env on the
# library path.  This wrapper injects that environment, then hands over to
# the Python assertions in worker_lifecycle.py.
#
# Usage: worker_lifecycle.sh <path-to-nova-binary>
set -u

BIN="${1:?usage: worker_lifecycle.sh <path-to-nova-binary>}"
ROOT="$(cd "$(dirname "$BIN")" && pwd)"
ENV_DIR="$ROOT/.pixi/envs/default"

if [ ! -x "$BIN" ]; then
    echo "SKIP: nova binary not found at $BIN (run_tests API build first)" >&2
    exit 0
fi
if [ ! -d "$ENV_DIR" ]; then
    echo "SKIP: pixi env not found at $ENV_DIR" >&2
    exit 0
fi

export NOVA_BIN="$BIN"
export LD_LIBRARY_PATH="$ENV_DIR/lib:${LD_LIBRARY_PATH:-}"
export CONDA_PREFIX="$ENV_DIR"
export MODULAR_HOME="$ENV_DIR/share/max"
export PATH="$ENV_DIR/bin:$PATH"

exec python3 "$(cd "$(dirname "$0")" && pwd)/worker_lifecycle.py"
