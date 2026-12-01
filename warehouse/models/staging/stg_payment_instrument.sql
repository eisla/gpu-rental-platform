select
    op,
    cast(commit_ts as timestamptz) as commit_ts,
    instrument_id,
    party_id,
    valid_from,
    valid_to
from {{ source('raw', 'payment_instrument') }}
