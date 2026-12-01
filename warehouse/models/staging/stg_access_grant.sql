select
    op,
    cast(commit_ts as timestamptz) as commit_ts,
    grant_id,
    lease_id,
    server_id,
    scrub_event_id,
    granted_at,
    revoked_at
from {{ source('raw', 'access_grant') }}
