select
    op,
    cast(commit_ts as timestamptz) as commit_ts,
    settlement_id,
    settlement_type,
    kind,
    lease_id,
    customer_id,
    contract_id,
    {{ range_bound('settled_period', 1) }} as settled_start,
    {{ range_bound('settled_period', 2) }} as settled_end,
    billable_minutes,
    created_at
from {{ source('raw', 'settlement') }}
