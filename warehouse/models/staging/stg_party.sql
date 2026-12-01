select
    op,
    cast(commit_ts as timestamptz) as commit_ts,
    party_id,
    party_type,
    name,
    created_at
from {{ source('raw', 'party') }}
