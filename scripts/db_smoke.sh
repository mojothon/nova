#!/usr/bin/env bash
# Dockerized external-DB smoke: PostgreSQL + MySQL drivers for nova.
#
# Closes A-layer gap #3 ("PG/MySQL ORM"): no CI job ever touched a real
# Postgres or MySQL.  This script brings up the containers from
# deploy/docker-compose.db.yml, waits for both healthchecks, then runs:
#
#   1. tests/test_async_orm.mojo   - the full async-PG ORM suite
#                                    (AsyncEngine + asyncpg, NOVA_TEST_PG_URL)
#   2. tests/test_db_smoke.mojo    - sync driver smoke on PG + MySQL
#                                    (connect / DDL / CRUD / tx / close)
#   3. tests/test_async_orm_mysql.mojo - async ORM on MySQL
#                                    (AsyncEngine thread-pool mysql.connector
#                                    backend, NOVA_TEST_MYSQL_URL)
#
# Graceful degradation (each prints "SKIP:" and exits 0 so run_tests.sh
# counts a skip instead of a failure):
#   - docker / docker compose v2 missing
#   - image pull or `compose up` failing (offline CI runners)
#   - Python DB drivers not installable from PyPI
#   - containers never become healthy
#
# The pixi environment must be active for `pixi run` (run_tests.sh runs
# this from the repo root, which is a pixi project).
set -u

# CI opts into strict mode; local runs keep graceful SKIP behavior by default.
STRICT="${NOVA_DB_STRICT:-0}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE="$ROOT/deploy/docker-compose.db.yml"
DRIVER_LOG=/tmp/nova_db_smoke_driver.log
ASYNC_LOG=/tmp/nova_db_smoke_async.log
ASYNC_MYSQL_LOG=/tmp/nova_db_smoke_async_mysql.log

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

command -v docker >/dev/null 2>&1 || skip "docker not installed"
docker compose version >/dev/null 2>&1 || skip "docker compose v2 unavailable"

cleanup() { docker compose -f "$COMPOSE" down >/dev/null 2>&1 || true; }
trap cleanup EXIT

# Python drivers must be importable from the pixi env.
pixi run python -c "import psycopg2"      >/dev/null 2>&1 \
    || pixi run python -m pip install --quiet psycopg2-binary \
    || skip "cannot install psycopg2-binary (no PyPI access?)"
pixi run python -c "import mysql.connector" >/dev/null 2>&1 \
    || pixi run python -m pip install --quiet mysql-connector-python \
    || skip "cannot install mysql-connector-python (no PyPI access?)"
# asyncpg drives the async PG ORM suite below; pixi.toml now pins it as a
# pypi-dependency, the pip fallback here covers envs that predate that pin.
pixi run python -c "import asyncpg" >/dev/null 2>&1 \
    || pixi run python -m pip install --quiet asyncpg \
    || skip "cannot install asyncpg (no PyPI access?)"

# Pull + start (image pulls need network; a failure here is a skip).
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

fail=0
skipped=0

# 1) Full async-PG ORM suite (nova's real PG ORM path).
# The suite itself prints "SKIP:" and exits 0 when asyncpg/PG are missing;
# surfacing that as SKIP (not PASS) keeps the dark-PASS hole closed for
# CI runners that reach docker but not PyPI.
echo "=== async PG ORM suite (test_async_orm.mojo) ==="
if ! NOVA_TEST_PG_URL="$PG_URL" pixi run mojo run -I src "$ROOT/tests/test_async_orm.mojo" >"$ASYNC_LOG" 2>&1; then
    echo "FAIL: async PG ORM suite failed"
    cat "$ASYNC_LOG"
    fail=1
elif grep -q "SKIP:" "$ASYNC_LOG"; then
    skipped=1
    [ "$STRICT" -eq 0 ] || fail=1
    echo "SKIP: async PG ORM suite (asyncpg or PostgreSQL unavailable)"
    cat "$ASYNC_LOG"
else
    tail -3 "$ASYNC_LOG"
fi

# 2) Sync driver smoke on PG + MySQL.
echo "=== sync driver smoke PG + MySQL (test_db_smoke.mojo) ==="
if ! NOVA_TEST_PG_URL="$PG_URL" NOVA_TEST_MYSQL_URL="$MYSQL_URL" \
        pixi run mojo run -I src "$ROOT/tests/test_db_smoke.mojo" >"$DRIVER_LOG" 2>&1; then
    echo "FAIL: driver smoke failed"
    cat "$DRIVER_LOG"
    fail=1
elif grep -q "SKIP:" "$DRIVER_LOG"; then
    skipped=1
    [ "$STRICT" -eq 0 ] || fail=1
fi
tail -5 "$DRIVER_LOG"

# 3) Async ORM on MySQL (AsyncEngine + thread-pool mysql.connector).
echo "=== async MySQL ORM suite (test_async_orm_mysql.mojo) ==="
if ! NOVA_TEST_MYSQL_URL="$MYSQL_URL" \
        pixi run mojo run -I src "$ROOT/tests/test_async_orm_mysql.mojo" >"$ASYNC_MYSQL_LOG" 2>&1; then
    echo "FAIL: async MySQL ORM suite failed"
    cat "$ASYNC_MYSQL_LOG"
    fail=1
elif grep -q "SKIP:" "$ASYNC_MYSQL_LOG"; then
    skipped=1
    [ "$STRICT" -eq 0 ] || fail=1
    echo "SKIP: async MySQL ORM suite (mysql.connector or MySQL unavailable)"
    cat "$ASYNC_MYSQL_LOG"
else
    tail -3 "$ASYNC_MYSQL_LOG"
fi

echo ""
if [ "$fail" -eq 0 ] && [ "$skipped" -eq 1 ]; then
    skip "dockerized PG/MySQL smoke contains skipped suites"
elif [ "$fail" -eq 0 ]; then
    echo "PASS: dockerized PG/MySQL smoke (async PG+MySQL ORM + sync drivers)"
else
    echo "FAIL: see $ASYNC_LOG / $ASYNC_MYSQL_LOG / $DRIVER_LOG"
fi
exit "$fail"
