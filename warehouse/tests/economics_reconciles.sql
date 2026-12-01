-- The economics view loses nothing: each column's total equals its source, so a join that drops or
-- doubles rows fails here. Money against the Platform's lease and inference legs in the ledger, cost against the
-- upfront amounts (B3 covers fct_amortized_cost itself), contracted minutes against the book.
with contracts as (   -- current upfront amount per contract
    select distinct contract_id, upfront_amount
    from {{ ref('dim_server') }}
),

platform_legs as (
    select e.kind, e.entry_type, e.amount, l.level
    from {{ ref('fct_ledger_entry') }} e
    join {{ ref('dim_lease') }} l on l.lease_id = e.lease_id and l.is_current
    join {{ ref('dim_party') }} p on p.party_id = e.party_id and p.party_type = 'platform'
),

view_totals as (
    select
        sum(contracted_minutes) as contracted_minutes,
        sum(primary_revenue) as primary_revenue,
        sum(re_lease_take) as re_lease_take,
        sum(inference_take) as inference_take,
        sum(refunds) as refunds,
        sum(amortized_cost) as amortized_cost,
        sum(margin) as margin
    from {{ ref('economics_server_month') }}
),

source_totals as (
    select
        (select count(*) * 60 from {{ ref('fct_server_hour') }}) as contracted_minutes,
        (select sum(amount) from platform_legs
            where kind = 'charge' and entry_type = 'lessor_credit' and level = 1) as primary_revenue,
        (select sum(amount) from platform_legs
            where kind = 'charge' and entry_type = 'take' and level = 2) as re_lease_take,
        -- inference legs have no lease, so platform_legs (joined to dim_lease) drops them
        (select coalesce(sum(e.amount), 0) from {{ ref('fct_ledger_entry') }} e
            join {{ ref('dim_party') }} p on p.party_id = e.party_id and p.party_type = 'platform'
            where e.settlement_type = 'inference' and e.entry_type = 'take'
              and cast(e.settled_start as date) <= (select max(cast(event_ts as date)) from {{ source('archive', 'inference_event') }})) as inference_take,   -- hot days are not in the view yet
        -- customer-days with events, settled or rounded to 0: each is off by at most 0.00005 in the ledger
        (select count(*) from (select distinct customer_id, cast(hour_start as date)
                               from {{ ref('fct_inference_hour') }}) d) as inference_days,
        (select coalesce(sum(amount), 0) from platform_legs where kind = 'refund') as refunds,
        (select sum(upfront_amount) from contracts) as amortized_cost
)

select v.*, s.contracted_minutes as src_minutes, s.primary_revenue as src_revenue,
       s.re_lease_take as src_take, s.inference_take as src_inference_take, s.refunds as src_refunds, s.amortized_cost as src_cost
from view_totals v
cross join source_totals s
where v.contracted_minutes <> s.contracted_minutes
    or round(v.primary_revenue, 2) <> round(s.primary_revenue, 2)
    or round(v.re_lease_take, 2) <> round(s.re_lease_take, 2)
    or abs(v.inference_take - s.inference_take) > 0.00005 * s.inference_days   -- the ledger's per customer-day rounding
    or round(v.refunds, 2) <> round(s.refunds, 2)
    or round(v.amortized_cost, 2) <> round(s.amortized_cost, 2)
    -- half a cent plus the inference rounding bound, not rounded on both sides: the margin now carries it
    or abs(v.margin - (s.primary_revenue + s.re_lease_take + s.inference_take + s.refunds - s.amortized_cost))
       > 0.005 + 0.00005 * s.inference_days
