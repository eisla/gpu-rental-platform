select
    op,
    cast(commit_ts as timestamptz) as commit_ts,
    from_state,
    to_state,
    reason_required
from {{ source('raw', 'allowed_transition') }}
