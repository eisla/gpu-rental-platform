#!/usr/bin/env bash
# Partitioning, retention, the archive and the demo, end to end on local Docker Postgres (container pg17). Writes its evidence to cluster-trace-gpu-v2026/outputs/m6/.
#   scripts/m6_local.sh
# 1. Rebuild gpu_m5_week and run every test and check (scripts/m5_local.sh), then sql/tests/archive.sql.
# 2. Partitioning and retention evidence on the full week (plans.txt, retention.txt).
# 3. Archive as of 2026-04-27 (5 days leave, 2 stay hot), then as of 2026-04-29 (the rest), with the batch
#    checks after each (archive.txt). Uploads to s3://$LAKE_BUCKET/archive/; reruns overwrite (versioned).
# 4. Demo: story 2 on a fresh gpu_demo, ending with its closing check; then six bad writes that must each
#    fail with their rule's error (demo.txt, integrity.txt).
# Fails on any FAIL, unexpected ERROR, or a missing expected error.
set -euo pipefail
cd "$(dirname "$0")/.."

OUT=cluster-trace-gpu-v2026/outputs/m6
mkdir -p "$OUT"
export LAKE_BUCKET="${LAKE_BUCKET:-$(terraform -chdir=infra output -raw lake_bucket)}"

run() { docker exec -w /tmp/repo pg17 psql -U postgres -q -v ON_ERROR_STOP=1 "$@"; }
fresh() { docker exec pg17 dropdb -U postgres --if-exists "$1"; docker exec pg17 createdb -U postgres "$1"; }
fail() { echo "evidence run: FAIL ($1)"; exit 1; }
clean() { ! grep -qE "FAIL|ERROR:|error:" "$1" || { cat "$1"; fail "$2"; }; }

# --- 1. The week and the SQL tests --------------------------------------------------------------
scripts/m5_local.sh >"$OUT/m5_local.txt" 2>&1 || { cat "$OUT/m5_local.txt"; fail "m5_local.sh"; }
run -d gpu_m5_tests -f sql/tests/archive.sql >"$OUT/archive_tests.txt" 2>&1 || true
clean "$OUT/archive_tests.txt" "sql/tests/archive.sql"

# --- 2. Evidence, on the full week ---------------------------------------------------------------
run -d gpu_m5_week -f sql/evidence/partitioning.sql >"$OUT/plans.txt" 2>&1 || { cat "$OUT/plans.txt"; fail "partitioning"; }
run -d gpu_m5_week -f sql/evidence/retention.sql >"$OUT/retention.txt" 2>&1 || { cat "$OUT/retention.txt"; fail "retention"; }
[ "$(grep -c "ERROR:" "$OUT/retention.txt")" -eq 1 ] && grep -q "default partition exists" "$OUT/retention.txt" \
    || { cat "$OUT/retention.txt"; fail "retention: expected exactly the CONCURRENTLY error"; }

# --- 3. Archive -----------------------------------------------------------------------------------
state() {   # the manifest and the day partitions still attached
    run -d gpu_m5_week -c "select day, row_count, input_tokens, output_tokens, s3_key from inference_archive order by day" \
        -c "select c.relname as still_in_postgres from pg_inherits i join pg_class c on c.oid = i.inhrelid
            where i.inhparent = 'inference_event'::regclass order by 1"
}
counts() { run -d gpu_m5_week -At -c "select (select count(*) from inference_archive) || ' ' || (select count(*)
           from pg_inherits i join pg_class c on c.oid = i.inhrelid where i.inhparent = 'inference_event'::regclass
           and c.relname ~ '^inference_event_[0-9]{8}$')"; }
: >"$OUT/archive.txt"
for as_of in 2026-04-27 2026-04-29; do
    { echo "== archive as of $as_of"; uv run python -m gpu_data.archive --as-of "$as_of"
      echo "== batch checks"; run -d gpu_m5_week -f sql/checks/batch_checks.sql
      echo "== state"; state; } >>"$OUT/archive.txt" 2>&1 || { cat "$OUT/archive.txt"; fail "archive as of $as_of"; }
    clean "$OUT/archive.txt" "archive as of $as_of"
done
[ "$(counts)" = "7 0" ] || { cat "$OUT/archive.txt"; fail "expected 7 archived days and no day partitions, got $(counts)"; }

# --- 4. Demo -----------------------------------------------------------------------------------
fresh gpu_demo
run -d gpu_demo -f sql/schema.sql
run -d gpu_demo -e -f sql/demo/story2.sql >"$OUT/demo.txt" 2>&1 || true   # the grep below decides
! grep -qE "\| FAIL *$|ERROR:|error:" "$OUT/demo.txt" || { cat "$OUT/demo.txt"; fail "demo"; }   # -e echoes the check's SQL, so match result cells
[ "$(grep -cE "\| PASS *$" "$OUT/demo.txt")" -eq 17 ] || fail "demo: expected 17 PASS lines (13 settlements, 4 totals)"

# integrity.sql turns ON_ERROR_STOP off itself: each statement is meant to fail.
run -d gpu_demo -b -f sql/demo/integrity.sql >"$OUT/integrity.txt" 2>&1 || true
# I1 and I11 are exclusion constraints, so psql names the constraint, not the rule's code.
for rule in i1_one_holder "I5:" "I7:" "I10:" i11_lease_once "append-only:"; do
    grep -qF "$rule" <(grep "ERROR:" "$OUT/integrity.txt") || { cat "$OUT/integrity.txt"; fail "no $rule error"; }
done
[ "$(grep -c "ERROR:" "$OUT/integrity.txt")" -eq 6 ] || { cat "$OUT/integrity.txt"; fail "expected exactly 6 errors"; }
! grep -q "error:" "$OUT/integrity.txt" || { cat "$OUT/integrity.txt"; fail "psql itself reported an error"; }   # lowercase: psql, not the server

echo "evidence run: PASS"
