select
    op,
    cast(commit_ts as timestamptz) as commit_ts,
    entry_id,
    settlement_id,
    party_id,
    entry_type,
    amount,
    reverses_entry_id,
    posted_at
from {{ source('raw', 'ledger_entry') }}
