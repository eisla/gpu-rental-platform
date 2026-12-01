-- Current type and name per party. Facts join on party_id; party_history keeps the earlier names.
select
    party_id,
    party_type,
    name,
    created_at
from {{ ref('party_history') }}
where is_current
