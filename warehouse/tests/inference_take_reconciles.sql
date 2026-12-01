-- Inference take (design.md, archive #12), two levels.
-- Customer-day: fct_inference_hour's charge, rounded as settle_inference() rounds, equals the ledger exactly.
-- Month: the economics view's inference take (unrounded) is within the ledger's own rounding: at most
-- 0.00005 per customer-day with events, settled or rounded to 0 (those post nothing). Months with no
-- inference count as 0 on both sides; the view has every month of every contract.
-- Only days up to the latest archived day: later days are still hot in Postgres, settled in the ledger
-- but not yet in the warehouse. Assumes inference settles one UTC day at a time, so settled_start's
-- date is the settled day, and that the archive has no gaps (inference_archive_complete).
with ledger_day as (
    select customer_id, cast(settled_start as date) as settled_day, sum(amount) as charged
    from {{ ref('fct_ledger_entry') }}
    where settlement_type = 'inference' and entry_type = 'charge'
      and cast(settled_start as date) <= (select max(cast(event_ts as date)) from {{ source('archive', 'inference_event') }})
    group by 1, 2
),

warehouse_day as (
    select customer_id, cast(hour_start as date) as settled_day, round(sum(charge), 4) as charged
    from {{ ref('fct_inference_hour') }}
    group by 1, 2
    having round(sum(charge), 4) <> 0   -- settle_inference() posts nothing when the charge rounds to 0
),

event_month as (   -- customer-days with events, the ones the ledger may have rounded
    select cast(date_trunc('month', settled_day) as date) as month_start, count(*) as customer_days
    from (select distinct customer_id, cast(hour_start as date) as settled_day from {{ ref('fct_inference_hour') }}) d
    group by 1
),

ledger_month as (
    select
        cast(date_trunc('month', e.settled_start) as date) as month_start,
        sum(e.amount) as take
    from {{ ref('fct_ledger_entry') }} e
    join {{ ref('dim_party') }} p on p.party_id = e.party_id and p.party_type = 'platform'
    where e.settlement_type = 'inference' and e.entry_type = 'take'
      and cast(e.settled_start as date) <= (select max(cast(event_ts as date)) from {{ source('archive', 'inference_event') }})
    group by 1
),

view_month as (
    select month_start, sum(inference_take) as take
    from {{ ref('economics_server_month') }}
    group by 1
)

select
    'customer-day' as level,
    coalesce(l.customer_id, w.customer_id) as customer_id,
    coalesce(l.settled_day, w.settled_day) as period_start,
    l.charged as ledger,
    w.charged as warehouse
from ledger_day l
full outer join warehouse_day w on w.customer_id = l.customer_id and w.settled_day = l.settled_day
where l.charged is null or w.charged is null or l.charged <> w.charged

union all

select
    'month',
    null,
    coalesce(l.month_start, v.month_start),
    l.take,
    v.take
from ledger_month l
full outer join view_month v on v.month_start = l.month_start
left join event_month m on m.month_start = coalesce(l.month_start, v.month_start)
where abs(coalesce(l.take, 0) - coalesce(v.take, 0)) > 0.00005 * coalesce(m.customer_days, 0)
