-- The generated week's money equals the stories doc (docs/releasing-prototype/stories.md), to the
-- cent. Run on a database loaded with the generated week:
--   psql -v ON_ERROR_STOP=1 -d <db> -f sql/checks/story_amounts.sql
-- 1. Each customer's charges (refunds included), lessor credits, and the Platform's take on their leases.
-- 2. Story 3's rule for every customer and day with inference events: the charge is the day's tokens at
--    the price table, recomputed here from the events, and the take equals the charge.

\set ON_ERROR_STOP on

with expected (name, charge, credit, take) as (values
    ('Owner K',       504.00, 0,       0),
    ('Owner L',       504.00, 0,       0),
    ('Owner M',       504.00, 0,       0),
    ('Owner O',       504.00, 187.875, 0),        -- story 1
    ('R Labs',        250.50, 0,       62.625),   -- story 1, renamed from Renter R
    ('Owner P',       486.00, 201.375, 0),        -- story 2, after its refund
    ('Renter S',      268.50, 0,       67.125),   -- story 2, after its refund
    ('Owner Q',       216.00, 0,       0),        -- story 3
    ('Owner U',       252.00, 0,       0),
    ('Owner V',       487.50, 0,       0),
    ('Spot Renter T', 200.40, 0,       0),
    ('Spot Renter Y', 144.00, 0,       0)
),

own as (            -- legs posted to the party itself
    select party_id,
           sum(amount) filter (where entry_type = 'charge') as charge,
           sum(amount) filter (where entry_type = 'lessor_credit') as credit
    from ledger_entry
    group by 1
),

take as (           -- the Platform's take on leases the party holds
    select l.lessee_id as party_id, sum(e.amount) as take
    from ledger_entry e
    join settlement s using (settlement_id)
    join lease l using (lease_id)
    where e.entry_type = 'take'
    group by 1
),

actual as (
    select p.name, coalesce(o.charge, 0) as charge, coalesce(o.credit, 0) as credit, coalesce(t.take, 0) as take
    from party p
    left join own o using (party_id)
    left join take t using (party_id)
    where p.party_type = 'customer'
)

select x.name, x.charge, a.charge as got_charge, x.credit, a.credit as got_credit, x.take, a.take as got_take,
       case when (x.charge, x.credit, x.take) = (a.charge, a.credit, a.take) then 'PASS' else 'FAIL' end as result
from expected x
left join actual a using (name)
order by x.name;

with by_day as (
    select e.customer_id, date_trunc('day', e.event_ts at time zone 'UTC') as day,
           round(sum(e.input_tokens * pr.input_per_mtok + e.output_tokens * pr.output_per_mtok) / 1000000, 4) as expected
    from inference_event e
    join inference_price pr using (model)
    group by 1, 2
),

posted as (
    select s.customer_id, lower(s.settled_period) at time zone 'UTC' as day,
           sum(e.amount) filter (where e.entry_type = 'charge') as charge,
           sum(e.amount) filter (where e.entry_type = 'take') as take
    from settlement s
    join ledger_entry e using (settlement_id)
    where s.settlement_type = 'inference'
    group by 1, 2
)

select p.name, d.day::date, d.expected, x.charge, x.take,
       case when x.charge = d.expected and x.take = x.charge then 'PASS' else 'FAIL' end as result   -- unsettled: FAIL
from by_day d
join party p on p.party_id = d.customer_id
left join posted x using (customer_id, day)
order by 1, 2;
