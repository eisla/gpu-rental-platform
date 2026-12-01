-- Ledger at entry grain: every leg, reversal and refund stays visible (design.md, warehouse #4).
-- server_id comes from the lease for lease settlements; inference and supply settlements have none.
select
    e.entry_id,
    e.settlement_id,
    e.party_id,
    e.entry_type,
    e.amount,
    e.reverses_entry_id,
    e.posted_at,
    s.settlement_type,
    s.kind,
    s.lease_id,
    s.customer_id,
    s.contract_id,
    s.settled_start,
    s.settled_end,
    s.billable_minutes,
    l.server_id
from {{ latest_version(ref('stg_ledger_entry'), 'entry_id') }} as e
join {{ latest_version(ref('stg_settlement'), 'settlement_id') }} as s on s.settlement_id = e.settlement_id
left join {{ ref('dim_lease') }} l on l.lease_id = s.lease_id and l.is_current
