#!/usr/bin/env bash
# The prototype's week end to end on local Docker Postgres (container pg17): generate, load, settle, invoice,
# then every SQL test and check. Fails if any of them prints FAIL or errors.
#   scripts/m5_local.sh
# The SQL tests run in their own database (they bring their own fixtures and roll back); the week
# loads into gpu_m5_week, which is left in place for queries.
set -euo pipefail
cd "$(dirname "$0")/.."

uv run python -m gpu_data.synth >/dev/null
docker exec pg17 mkdir -p /tmp/repo/sql /tmp/repo/cluster-trace-gpu-v2026/outputs/m5
docker cp sql/. pg17:/tmp/repo/sql/
docker cp cluster-trace-gpu-v2026/outputs/select_servers.csv pg17:/tmp/repo/cluster-trace-gpu-v2026/outputs/
docker cp cluster-trace-gpu-v2026/outputs/m5/. pg17:/tmp/repo/cluster-trace-gpu-v2026/outputs/m5/

run() { docker exec -w /tmp/repo pg17 psql -U postgres -q -v ON_ERROR_STOP=1 "$@"; }
fresh() { docker exec pg17 dropdb -U postgres --if-exists "$1"; docker exec pg17 createdb -U postgres "$1"; }

fresh gpu_m5_tests
run -d gpu_m5_tests -f sql/schema.sql
fresh gpu_m5_week
run -d gpu_m5_week -f sql/schema.sql -f cluster-trace-gpu-v2026/outputs/m5/base.sql \
    -f cluster-trace-gpu-v2026/outputs/m5/week.sql

out=$({ for f in sql/tests/invariants.sql sql/tests/settlement.sql sql/tests/partitions.sql; do
          echo "== $f"; run -d gpu_m5_tests -f "$f"
      done
      for f in sql/checks/batch_checks.sql sql/checks/story_amounts.sql; do
          echo "== $f"; run -d gpu_m5_week -f "$f"
      done; } 2>&1)   # psql errors go to stderr; capture them, since $(...) ignores set -e
echo "$out"
if grep -qE "FAIL|ERROR:" <<<"$out"; then echo "local run: FAIL"; exit 1; fi
echo "local run: PASS"
