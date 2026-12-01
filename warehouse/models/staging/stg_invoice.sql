-- billing_month is a whole UTC month ([first, first of next), checked in Postgres), so its start date is enough.
select
    op,
    cast(commit_ts as timestamptz) as commit_ts,
    invoice_id,
    party_id,
    payment_instrument_id,
    {{ range_bound('billing_month', 1, 'date') }} as billing_month,
    total,
    issued_at
from {{ source('raw', 'invoice') }}
