-- Accumulating snapshot: one row per lease, its current terms plus milestones and money.
-- Handover time runs from the period start to the first access grant, not from creation: a lease
-- booked ahead would otherwise count its wait as handover. Capacity leases have no grant.
-- created_at (a Postgres default) and activated_at / closed_at (commit times from the change log) are pipeline
-- time, not business time. A replayed week runs in seconds; use period_start and period_end for when a lease ran.
with milestones as (
    select
        lease_id,
        min(case when status = 'active' then valid_from end) as activated_at,
        min(case when status in ('ended', 'cancelled') then valid_from end) as closed_at,
        count(*) as versions
    from {{ ref('lease_history') }}
    group by 1
),

grants as (
    select lease_id, min(granted_at) as first_granted_at, count(*) as grants
    from {{ ref('access_grant_history') }}
    where is_current
    group by 1
),

money as (
    select
        lease_id,
        sum(case when entry_type = 'charge' and kind = 'charge' then amount else 0 end) as charged_amount,
        sum(case when entry_type = 'charge' and kind = 'refund' then amount else 0 end) as refunded_amount,
        sum(case when entry_type = 'take' then amount else 0 end) as net_take_amount   -- refunds included, unlike charged_amount
    from {{ ref('fct_ledger_entry') }}
    where lease_id is not null
    group by 1
)

select
    l.lease_id,
    l.server_id,
    l.level,
    l.lease_type,
    l.lessor_id,
    l.lessee_id,
    l.parent_lease_id,
    l.listing_id,
    l.price_per_min,
    l.take_rate,
    l.period_start,
    l.period_end,
    l.status,
    l.end_reason,
    l.recall_notice_at,
    l.created_at,
    m.activated_at,
    m.closed_at,
    m.versions,
    g.first_granted_at,
    coalesce(g.grants, 0) as grants,
    {{ minutes_between('l.period_start', 'g.first_granted_at') }} as handover_minutes,
    case when l.status = 'cancelled' then 0 else {{ minutes_between('l.period_start', 'l.period_end') }} end as held_minutes,
    coalesce(mo.charged_amount, 0) as charged_amount,
    coalesce(mo.refunded_amount, 0) as refunded_amount,
    coalesce(mo.net_take_amount, 0) as net_take_amount
from {{ ref('dim_lease') }} l
join milestones m on m.lease_id = l.lease_id
left join grants g on g.lease_id = l.lease_id
left join money mo on mo.lease_id = l.lease_id
where l.is_current
