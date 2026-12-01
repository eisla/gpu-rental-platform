select
    op,
    cast(commit_ts as timestamptz) as commit_ts,
    server_id,
    contract_id,
    cluster_id,
    gpu_spec,
    gpu_count,
    available_from
from {{ source('raw', 'server') }}
