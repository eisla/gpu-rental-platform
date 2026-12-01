select
    op,
    cast(commit_ts as timestamptz) as commit_ts,
    event_id,
    server_id,
    event_ts,
    from_state,
    to_state,
    reason
from {{ source('raw', 'hardware_event') }}
