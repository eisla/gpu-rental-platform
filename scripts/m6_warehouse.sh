#!/usr/bin/env bash
# Warehouse evidence: reload the lake (raw_cdc and the inference archive), dbt build, and the inference
# take figures, all into cluster-trace-gpu-v2026/outputs/m6/warehouse.txt. Needs the Redshift tunnel:
#   scripts/start_ssm.sh redshift      # other terminal
#   scripts/m6_warehouse.sh
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=cluster-trace-gpu-v2026/outputs/m6/warehouse.txt

{
    echo "== load_raw"; scripts/dbt.sh run-operation load_raw
    echo "== build"; scripts/dbt.sh build
    echo "== archive by day"
    scripts/dbt.sh show --limit 10 --inline "select cast(event_ts as date) as day, count(*) as events,
        sum(input_tokens)::varchar as input_tokens, min(event_ts)::varchar as first_ts, max(event_ts)::varchar as last_ts
        from {{ source('archive', 'inference_event') }} group by 1 order by 1"
    echo "== inference take by server, April"
    scripts/dbt.sh show --inline "select server_id, inference_take::varchar as inference_take,
        (primary_revenue + re_lease_take + refunds)::varchar as lease_money, amortized_cost::varchar as amortized_cost,
        margin::varchar as margin from {{ ref('economics_server_month') }}
        where month_start = '2026-04-01' and inference_take <> 0 order by 1"
    echo "== customer-day reconciliation"
    scripts/dbt.sh show --inline "with w as (select customer_id, cast(hour_start as date) as d, sum(charge) as c
            from {{ ref('fct_inference_hour') }} group by 1, 2),
        l as (select customer_id, cast(settled_start as date) as d, sum(amount) as a from {{ ref('fct_ledger_entry') }}
            where settlement_type = 'inference' and entry_type = 'charge' group by 1, 2)
        select count(*) as customer_days, sum(case when round(w.c, 4) = l.a then 1 else 0 end) as exact,
            sum(w.c)::varchar as warehouse_unrounded, sum(l.a)::varchar as ledger, (sum(w.c) - sum(l.a))::varchar as diff,
            (select count(*) from {{ ref('fct_inference_hour') }}) as fct_inference_hour_rows
        from w join l using (customer_id, d)"
} >"$OUT" 2>&1 || true   # set -e is off inside a { } || list, so the output decides
grep -E "Done\. PASS" "$OUT"
if grep -qE "Encountered an error|ERROR=[1-9]|Database Error" "$OUT" || ! grep -q "ERROR=0" "$OUT"; then
    grep -E -A3 "Database Error|ERROR" "$OUT" | head -30; echo "warehouse: FAIL"; exit 1
fi
echo "warehouse: PASS ($OUT)"
