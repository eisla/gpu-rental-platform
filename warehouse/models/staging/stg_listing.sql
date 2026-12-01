select
    op,
    cast(commit_ts as timestamptz) as commit_ts,
    listing_id,
    server_id,
    holder_id,
    holder_lease_id,
    {{ range_bound('offer_period', 1) }} as offer_start,
    {{ range_bound('offer_period', 2) }} as offer_end,
    lease_type,
    all_or_nothing = 'true' as all_or_nothing,
    price_per_min,
    expires_at,
    status,
    created_at
from {{ source('raw', 'listing') }}
