#!/usr/bin/env bash
# dbt against Redshift Serverless, through the SSM tunnel on localhost:15439.
#   scripts/start_ssm.sh redshift          # other terminal, leave running
#   scripts/dbt.sh debug
#   scripts/dbt.sh run-operation load_raw
#   scripts/dbt.sh build
# The admin password comes from Secrets Manager on each run and the bucket name from a Terraform output;
# neither is written to a file.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)

nc -z -G 2 localhost 15439 2>/dev/null || {
    echo "no tunnel on localhost:15439; run: scripts/start_ssm.sh redshift" >&2
    exit 1
}

REDSHIFT_PASSWORD=$(aws secretsmanager get-secret-value \
    --secret-id "$(terraform -chdir="$root/infra" output -raw redshift_admin_secret_arn)" \
    --query SecretString --output text | python3 -c 'import json,sys; print(json.load(sys.stdin)["password"])')
LAKE_BUCKET=$(terraform -chdir="$root/infra" output -raw lake_bucket)
[ -n "$LAKE_BUCKET" ] || { echo "no lake_bucket output in infra/; has it been applied?" >&2; exit 1; }
export REDSHIFT_PASSWORD LAKE_BUCKET
export DBT_PROJECT_DIR="$root/warehouse" DBT_PROFILES_DIR="$root/warehouse"

exec uv run --project "$root" dbt "$@"
