-- SCD2 lease dimension: one row per lease version (status path, period end), from lease_history.
select
    lease_id,
    server_id,
    level,
    lease_type,
    lessor_id,
    lessee_id,
    parent_lease_id,
    listing_id,
    price_per_min,
    take_rate,
    period_start,
    period_end,
    status,
    end_reason,
    recall_notice_at,
    created_at,
    valid_from,
    valid_to,
    is_current
from {{ ref('lease_history') }}
