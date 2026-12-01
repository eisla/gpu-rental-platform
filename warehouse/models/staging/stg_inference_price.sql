select
    op,
    cast(commit_ts as timestamptz) as commit_ts,
    model,
    input_per_mtok,
    output_per_mtok
from {{ source('raw', 'inference_price') }}
