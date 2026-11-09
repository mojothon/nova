#!/usr/bin/env bash
# Dockerized fault injection for nova's PostgreSQL/MySQL paths.
#
# scripts/db_smoke.sh covers the happy path -- connect, DDL, CRUD, commit,
# rollback, close.  This script covers what happens when the server stops
# cooperating, which is the other half of gap #2 ("PG/MySQL 只跑过 docker
# 冒烟: 无高并发、无故障注入"):
#
#   tests/test_db_faults.mojo
#     PG    backend killed (pg_terminate_backend) -> raises, server still up
#     PG    statement_timeout fires               -> raises, connection usable
#     PG    killed mid-transaction                -> nothing half-applied
#     PG    unreachable port                      -> raises, no crash
#     PG    pool exhausted (max_size)             -> acquire raises
#     PG    dead connection returned to the pool  -> next acquire is usable
#     MySQL KILL CONNECTION                       -> raises, server still up
#     MySQL unreachable port                      -> raises, no crash
#
# Every fault is asserted as a before/after pair on the same statement: the
# statement must succeed first, then raise.  Without that control, "it
# raises" would also be satisfied by a server that was never reachable.
#
# Graceful degradation (each prints "SKIP:" and exits 0, so a runner without
# docker or without PyPI counts as a skip rather than a silent pass):
#   - docker / docker compose v2 missing
#   - image pull or `compose up` failing (offline CI runners)
#   - Python DB drivers not installable from PyPI
#   - containers never become healthy
set -u

# CI opts into strict mode; local runs keep graceful SKIP behavior by default.
STRICT="${NOVA_DB_STRICT:-0}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE="$ROOT/deploy/docker-compose.db.yml"
FAULT_LOG=/tmp/nova_db_faults.log

PG_URL="${NOVA_TEST_PG_URL:-postgresql://nova:nova@127.0.0.1:15432/nova_db}"
MYSQL_URL="${NOVA_TEST_MYSQL_URL:-mysql://nova:nova@127.0.0.1:13306/nova_db}"

case "$STRICT" in
    0|1) ;;
    *) echo "FAIL: NOVA_DB_STRICT must be 0 or 1"; exit 2 ;;
esac

skip() {
    if [ "$STRICT" -eq 1 ]; then
        echo "FAIL: $1 (NOVA_DB_STRICT=1)"
        exit 1
    fi
    echo "SKIP: $1"
    exit 0
}

cd "$ROOT" || exit 2

# A caller-provided NOVA_TEST_PG_URL / NOVA_TEST_MYSQL_URL points the suite
# at an already-running server (a local dev install, a k8s service) and the
# docker choreography is skipped entirely -- the Mojo test itself skips any
# backend it cannot reach, so a partial setup still runs the other backend.
if [ -z "${NOVA_TEST_PG_URL:-}" ] && [ -z "${NOVA_TEST_MYSQL_URL:-}" ]; then
    command -v docker >/dev/null 2>&1 || skip "docker not installed"
    docker compose version >/dev/null 2>&1 || skip "docker compose v2 unavailable"

    cleanup() { docker compose -f "$COMPOSE" down >/dev/null 2>&1 || true; }
    trap cleanup EXIT

    # The drivers are the same ones db_smoke.sh needs; both scripts pip-install
    # them when the pixi env predates them.
    pixi run python -c "import psycopg2" >/dev/null 2>&1 \
        || pixi run python -m pip install --quiet psycopg2-binary \
        || skip "cannot install psycopg2-binary (no PyPI access?)"
    pixi run python -c "import mysql.connector" >/dev/null 2>&1 \
        || pixi run python -m pip install --quiet mysql-connector-python \
        || skip "cannot install mysql-connector-python (no PyPI access?)"

    if ! docker compose -f "$COMPOSE" up -d --wait >/dev/null 2>&1; then
        docker compose -f "$COMPOSE" up -d >/dev/null 2>&1 || skip "compose up failed (offline?)"
        # --wait may be unavailable on older compose; poll healthchecks instead.
        healthy() { [ "$(docker inspect -f '{{.State.Health.Status}}' "$1" 2>/dev/null)" = "healthy" ]; }
        for _ in $(seq 1 60); do
            healthy nova_db_pg && healthy nova_db_mysql && break
            sleep 2
        done
        healthy nova_db_pg || skip "postgres container not healthy"
        healthy nova_db_mysql || skip "mysql container not healthy"
    fi
else
    echo "caller-provided DB URLs detected; using them directly (no docker)"
    pixi run python -c "import psycopg2" >/dev/null 2>&1 \
        || pixi run python -m pip install --quiet psycopg2-binary \
        || true
    pixi run python -c "import mysql.connector" >/dev/null 2>&1 \
        || pixi run python -m pip install --quiet mysql-connector-python \
        || true
fi

echo "=== fault injection PG + MySQL (test_db_faults.mojo) ==="
if ! NOVA_TEST_PG_URL="$PG_URL" NOVA_TEST_MYSQL_URL="$MYSQL_URL" \
        pixi run mojo run -I src "$ROOT/tests/test_db_faults.mojo" >"$FAULT_LOG" 2>&1; then
    echo "FAIL: fault injection suite failed"
    cat "$FAULT_LOG"
    exit 1
elif grep -q "SKIP:" "$FAULT_LOG"; then
    # A skipped backend must surface as a skip, never as a pass.
    cat "$FAULT_LOG"
    skip "fault injection suite (a backend was unreachable)"
fi

cat "$FAULT_LOG"
echo ""
echo "PASS: dockerized fault injection (PG kill/timeout/tx/pool + MySQL kill)"
