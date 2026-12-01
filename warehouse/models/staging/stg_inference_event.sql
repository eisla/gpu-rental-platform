-- The archive is not a change log: each event once, no op or commit_ts.
select
    event_id,
    event_ts,
    server_id,
    customer_id,
    model,
    input_tokens,
    output_tokens,
    latency_ms
from {{ source('archive', 'inference_event') }}
