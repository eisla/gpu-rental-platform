select
    op,
    cast(commit_ts as timestamptz) as commit_ts,
    server_id,
    day,
    hour,
    day_hr,
    used_gpu_hours,
    capacity_gpu_hours,
    occupancy,
    label,
    over_cap = 'true' as over_cap
from {{ source('raw', 'usage_hour') }}
