#!/usr/bin/env bash
# psql on the RDS database, through the SSM tunnel on localhost:15432.
#   scripts/rds-psql.sh                          interactive prompt
#   scripts/rds-psql.sh -f sql/seed/base.sql     -f paths are relative to the repo root
#   scripts/rds-psql.sh -c "select 1"
# The password comes from Secrets Manager on each run (RDS rotates it), never from a file.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)

nc -z -G 2 localhost 15432 2>/dev/null || {
    echo "no tunnel on localhost:15432; run: scripts/start_ssm.sh" >&2
    exit 1
}

PGPASSWORD=$(aws secretsmanager get-secret-value \
    --secret-id "$(terraform -chdir="$root/infra" output -raw rds_secret_arn)" \
    --query SecretString --output text | python3 -c 'import json,sys; print(json.load(sys.stdin)["password"])')
export PGPASSWORD

tty=-i                                   # -t only for a real terminal, so heredocs and pipes work
[ -t 0 ] && [ -t 1 ] && tty=-it

exec docker run --rm $tty -e PGPASSWORD -v "$root":/repo:ro -w /repo postgres:17 \
    psql "host=host.docker.internal port=15432 dbname=gpu_rental user=postgres sslmode=require" \
    -X -v ON_ERROR_STOP=1 "$@"
