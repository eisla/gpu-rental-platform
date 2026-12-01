#!/usr/bin/env bash
# SSM tunnel through the jump host. Run from any directory; Ctrl+C closes it.
#   scripts/start_ssm.sh            RDS      on localhost:15432
#   scripts/start_ssm.sh redshift   Redshift on localhost:15439
set -euo pipefail

infra="$(cd "$(dirname "$0")/.." && pwd)/infra"   # terraform output reads infra/'s state, wherever we run from
case "${1:-rds}" in
    rds)      output=rds_address;   port=5432; local_port=15432 ;;
    redshift) output=redshift_host; port=5439; local_port=15439 ;;
    *) echo "usage: $0 [rds|redshift]" >&2; exit 1 ;;
esac

bastion=$(terraform -chdir="$infra" output -raw bastion_id)
host=$(terraform -chdir="$infra" output -raw "$output")
[ -n "$bastion" ] && [ -n "$host" ] || { echo "empty terraform output in $infra; has it been applied?" >&2; exit 1; }

exec aws ssm start-session --target "$bastion" \
    --document-name AWS-StartPortForwardingSessionToRemoteHost \
    --parameters "host=$host,portNumber=$port,localPortNumber=$local_port"
