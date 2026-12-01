-- The demo's closing check: story 2's settlements and totals equal docs/releasing-prototype/stories.md.
-- Run on gpu_demo after sql/demo/story2.sql (its last step includes this file):
--   psql -v ON_ERROR_STOP=1 -d gpu_demo -f sql/demo/story2_check.sql
-- One line per settlement and per total, PASS or FAIL; a missing or extra settlement is a FAIL.

\set ON_ERROR_STOP on
set time zone 'UTC';

with expected (lessee, kind, period, minutes, charge, credit, take) as (values
    ('Owner P',  'charge', '[2026-04-20, 2026-04-21)'::tstzrange,       1440,  72.00,  72.00,    0),
    ('Owner P',  'charge', '[2026-04-21, 2026-04-22)',                  1440,  72.00,  72.00,    0),
    ('Owner P',  'charge', '[2026-04-22, 2026-04-23)',                  1440,  72.00,  72.00,    0),
    ('Owner P',  'charge', '[2026-04-23, 2026-04-24)',                  1440,  72.00,  72.00,    0),
    ('Owner P',  'charge', '[2026-04-24, 2026-04-25)',                  1440,  72.00,  72.00,    0),
    ('Owner P',  'charge', '[2026-04-25, 2026-04-26)',                  1440,  72.00,  72.00,    0),
    ('Owner P',  'charge', '[2026-04-26, 2026-04-27)',                  1440,  72.00,  72.00,    0),
    ('Renter S', 'charge', '[2026-04-22 00:30, 2026-04-23)',            1410,  70.50,  52.875,  17.625),
    ('Renter S', 'charge', '[2026-04-23, 2026-04-24)',                  1440,  72.00,  54.00,   18.00),
    ('Renter S', 'charge', '[2026-04-24, 2026-04-25)',                  1440,  72.00,  54.00,   18.00),
    ('Renter S', 'charge', '[2026-04-25, 2026-04-26)',                  1440,  72.00,  54.00,   18.00),
    ('Renter S', 'refund', '[2026-04-24 08:00, 2026-04-24 14:00)',       360, -18.00, -13.50,   -4.50),
    ('Owner P',  'refund', '[2026-04-24 08:00, 2026-04-24 14:00)',       360, -18.00, -18.00,    0)
),

actual as (
    select p.name as lessee, s.kind, s.settled_period as period, s.billable_minutes as minutes,
           sum(e.amount) filter (where e.entry_type = 'charge') as charge,
           sum(e.amount) filter (where e.entry_type = 'lessor_credit') as credit,
           coalesce(sum(e.amount) filter (where e.entry_type = 'take'), 0) as take
    from settlement s
    join lease l using (lease_id)
    join party p on p.party_id = l.lessee_id
    join ledger_entry e using (settlement_id)
    group by 1, 2, 3, 4
)

select coalesce(x.lessee, a.lessee) as lessee, coalesce(x.kind, a.kind) as kind,
       coalesce(x.period, a.period) as period, a.minutes, a.charge, a.credit, a.take,
       case when (x.minutes, x.charge, x.credit, x.take) = (a.minutes, a.charge, a.credit, a.take)
            then 'PASS' else 'FAIL' end as result
from expected x
full join actual a using (lessee, kind, period)
order by 1, 3, 2;

-- The week's totals from the stories doc.
with platform as (select party_id from party where party_type = 'platform'),

expected (what, amount) as (values
    ('Renter S pays',            268.50),
    ('Owner P pays',             486.00),
    ('Owner P is credited',      201.375),
    ('the Platform nets',        553.125)
),

actual (what, amount) as (
    select 'Renter S pays', sum(amount) from ledger_entry join party using (party_id)
        where name = 'Renter S' and entry_type = 'charge'
    union all
    select 'Owner P pays', sum(amount) from ledger_entry join party using (party_id)
        where name = 'Owner P' and entry_type = 'charge'
    union all
    select 'Owner P is credited', sum(amount) from ledger_entry join party using (party_id)
        where name = 'Owner P' and entry_type = 'lessor_credit'
    union all
    select 'the Platform nets', sum(amount) from ledger_entry where party_id = (select party_id from platform)
)

select x.what, x.amount as expected, a.amount as actual,
       case when x.amount = a.amount then 'PASS' else 'FAIL' end as result
from expected x
left join actual a using (what);
