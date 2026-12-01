select
    op,
    cast(commit_ts as timestamptz) as commit_ts,
    contract_id,
    supplier_id,
    supplier_type,
    {{ range_bound('term', 1) }} as term_start,
    {{ range_bound('term', 2) }} as term_end,
    upfront_amount
from {{ source('raw', 'supply_contract') }}
