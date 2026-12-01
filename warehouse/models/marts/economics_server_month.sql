{{ config(materialized='view') }}
-- One row per server per month of its supply contract (design.md, "The economics view").
-- Money is the Platform's own ledger legs, attributed to the month its settled period starts in:
--   primary_revenue  lessor credits to the Platform on primary leases (charge settlements)
--   re_lease_take    the Platform's take on re-leases (charge settlements)
--   refunds          the Platform's legs on refund settlements (negative): its lessor credit on a
--                    primary lease, only its take on a re-lease, since the owner's credit is reversed too
--   inference_take   the Platform's take on inference, which is the whole charge: fct_inference_hour's
--                    unrounded charge by the server that ran it (design.md, archive #12). Not rounded here: the
--                    ledger rounds per customer-day, and inference_take_reconciles bounds the difference
-- Limit: a settlement spanning two months lands in its first; prorate by minutes if that happens.
with platform as (
    select party_id from {{ ref('dim_party') }} where party_type = 'platform'
),

book as (
    select
        server_id,
        cast(date_trunc('month', hour_start) as date) as month_start,
        count(*) * 60 as contracted_minutes,
        sum(billable_minutes) as billable_minutes
    from {{ ref('fct_server_hour') }}
    group by 1, 2
),

platform_legs as (
    select e.server_id, e.settled_start, e.kind, e.entry_type, e.amount, l.level
    from {{ ref('fct_ledger_entry') }} e
    join {{ ref('dim_lease') }} l on l.lease_id = e.lease_id and l.is_current
    join platform p on p.party_id = e.party_id
),

money as (
    select
        server_id,
        cast(date_trunc('month', settled_start) as date) as month_start,
        sum(case when kind = 'charge' and entry_type = 'lessor_credit' and level = 1 then amount else 0 end) as primary_revenue,
        sum(case when kind = 'charge' and entry_type = 'take' and level = 2 then amount else 0 end) as re_lease_take,
        sum(case when kind = 'refund' then amount else 0 end) as refunds
    from platform_legs
    group by 1, 2
),

inference as (
    select
        server_id,
        cast(date_trunc('month', hour_start) as date) as month_start,
        sum(charge) as inference_take
    from {{ ref('fct_inference_hour') }}
    group by 1, 2
),

cost as (
    select
        server_id,
        cast(date_trunc('month', date_day) as date) as month_start,
        sum(amortized_cost) as amortized_cost
    from {{ ref('fct_amortized_cost') }}
    group by 1, 2
),

joined as (
    select
        b.server_id,
        b.month_start,
        b.contracted_minutes,
        b.billable_minutes,
        coalesce(m.primary_revenue, 0) as primary_revenue,
        coalesce(m.re_lease_take, 0) as re_lease_take,
        coalesce(i.inference_take, 0) as inference_take,
        coalesce(m.refunds, 0) as refunds,
        coalesce(c.amortized_cost, 0) as amortized_cost   -- full precision, so the year adds up to the upfront amount
    from book b
    left join money m on m.server_id = b.server_id and m.month_start = b.month_start
    left join inference i on i.server_id = b.server_id and i.month_start = b.month_start
    left join cost c on c.server_id = b.server_id and c.month_start = b.month_start
)

select
    server_id,
    month_start,
    contracted_minutes,
    billable_minutes,
    cast(billable_minutes / contracted_minutes as numeric(7, 6)) as utilization,
    primary_revenue,
    re_lease_take,
    inference_take,
    refunds,
    amortized_cost,
    primary_revenue + re_lease_take + inference_take + refunds - amortized_cost as margin
from joined
