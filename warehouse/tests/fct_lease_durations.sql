-- Lease durations make sense: access is never granted before the period starts, a lease holds
-- no negative time, and a cancelled lease holds none.
select lease_id, status, handover_minutes, held_minutes
from {{ ref('fct_lease') }}
where handover_minutes < 0
    or held_minutes < 0
    or (status = 'cancelled' and held_minutes <> 0)
