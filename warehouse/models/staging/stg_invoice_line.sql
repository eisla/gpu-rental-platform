select
    op,
    cast(commit_ts as timestamptz) as commit_ts,
    invoice_id,
    entry_id
from {{ source('raw', 'invoice_line') }}
