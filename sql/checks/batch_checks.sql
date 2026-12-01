-- Batch checks on Postgres: the rules too wide for a constraint or trigger, run after each load.
-- Each check returns the rows that break it, so an empty result means pass. The last query prints
-- one line per check with its violation count.
--   psql -v ON_ERROR_STOP=1 -d <db> -f sql/checks/batch_checks.sql
--
--   B1  every contracted server-minute is counted once: for each charged lease period, the net
--       billable minutes (charge minus refunds inside it) equal the lease minutes minus the minutes
--       the hardware was out of service, worked out here from hardware_event, independently of the
--       settlement functions. Scrubs are in service: a scrub inside a lease is billable.
--   B2  invoices equal the ledger: each invoice total is the sum of its lines, and each party's
--       charges for a month equal that month's invoice.
--   B3  amortized cost adds up: the supplier is paid each contract's upfront amount exactly.
--   B4  every supply contract covers at least one server.
--   I14 inference runs only on Platform capacity: every event falls inside a capacity lease
--       (lessor = lessee = the Platform, not cancelled) on its server.
--   A1  no strays: the default inference partition is empty (a clock or partition-creation bug).
--   A2  no lost days: every day with an inference settlement still has its partition, or has left
--       through archive_inference_day() and has an inference_archive row.

\set ON_ERROR_STOP on
set time zone 'UTC';   -- A2 turns settled periods into UTC days

create temp view check_result as

with hw as (             -- hardware state intervals; the last one runs on
    select server_id, to_state as state,
           tstzrange(event_ts, lead(event_ts) over (partition by server_id order by event_ts)) as during
    from hardware_event
),

first_event as (
    select server_id, min(event_ts) as at from hardware_event group by 1
),

charged as (        -- each lease charge settlement, with the refunds that fall inside it
    select c.settlement_id, c.lease_id, l.server_id, c.settled_period, c.billable_minutes as charged,
           coalesce((select sum(r.billable_minutes) from settlement r
                     where r.lease_id = c.lease_id and r.kind = 'refund' and r.settled_period <@ c.settled_period), 0) as refunded
    from settlement c
    join lease l using (lease_id)
    where c.settlement_type = 'lease' and c.kind = 'charge'
),

out_of_service as (  -- minutes of each charged period the hardware was not in service or scrubbing
    select c.settlement_id,
           coalesce(sum(extract(epoch from upper(c.settled_period * h.during) - lower(c.settled_period * h.during)) / 60)
                    filter (where h.state not in ('in_service', 'scrubbing') and c.settled_period && h.during), 0)
           + coalesce(max(extract(epoch from least(upper(c.settled_period), f.at) - lower(c.settled_period)) / 60)
                      filter (where lower(c.settled_period) < f.at), 0) as minutes
    from charged c
    left join hw h on h.server_id = c.server_id
    left join first_event f on f.server_id = c.server_id
    group by c.settlement_id
),

b1 as (
    select 'B1' as check_id,
           format('lease %s, %s: net billable %s (charged %s - refunded %s), book says %s',
                  c.lease_id, c.settled_period, c.charged - c.refunded, c.charged, c.refunded,
                  (extract(epoch from upper(c.settled_period) - lower(c.settled_period)) / 60 - o.minutes)::int) as detail
    from charged c
    join out_of_service o using (settlement_id)
    where c.charged - c.refunded
          <> extract(epoch from upper(c.settled_period) - lower(c.settled_period)) / 60 - o.minutes
),

charges_by_month as (  -- a charge belongs to the month its settled period starts in (UTC)
    select e.party_id, date_trunc('month', lower(s.settled_period) at time zone 'UTC')::date as month,
           sum(e.amount) as charged
    from ledger_entry e
    join settlement s using (settlement_id)
    where e.entry_type = 'charge'
    group by 1, 2
),

b2 as (
    select 'B2', format('invoice %s: total %s, its lines sum to %s', i.invoice_id, i.total, coalesce(sum(e.amount), 0))
    from invoice i
    left join invoice_line il using (invoice_id)
    left join ledger_entry e using (entry_id)
    group by i.invoice_id, i.total
    having i.total <> coalesce(sum(e.amount), 0)
    union all
    select 'B2', format('party %s, %s: charged %s, invoiced %s',
                        coalesce(c.party_id, i.party_id), coalesce(c.month, lower(i.billing_month)),
                        coalesce(c.charged, 0), coalesce(i.total::text, 'no invoice'))
    from charges_by_month c
    full join invoice i on i.party_id = c.party_id and lower(i.billing_month) = c.month
    where i.invoice_id is null or c.party_id is null or i.total <> c.charged
),

b3 as (
    select 'B3', format('contract %s: upfront %s, paid to the supplier %s', sc.contract_id, sc.upfront_amount,
                        coalesce(sum(e.amount), 0))
    from supply_contract sc
    left join settlement s on s.contract_id = sc.contract_id and s.settlement_type = 'supply'
    left join ledger_entry e on e.settlement_id = s.settlement_id and e.party_id = sc.supplier_id
    group by sc.contract_id, sc.upfront_amount
    having coalesce(sum(e.amount), 0) <> sc.upfront_amount
),

b4 as (
    select 'B4', format('contract %s covers no server', sc.contract_id)
    from supply_contract sc
    where not exists (select 1 from server s where s.contract_id = sc.contract_id)
),

i14 as (
    select 'I14', format('%s inference events on %s from %s to %s fall outside a Platform capacity lease',
                         count(*), e.server_id, min(e.event_ts), max(e.event_ts))
    from inference_event e
    where not exists (
        select 1 from lease l
        join party p on p.party_id = l.lessor_id and p.party_type = 'platform'
        where l.server_id = e.server_id and l.lessee_id = l.lessor_id and l.level = 1
          and l.status <> 'cancelled' and l.period @> e.event_ts)
    group by e.server_id
),

a1 as (
    select 'A1', format('%s inference events in the default partition, from %s to %s',
                        count(*), min(event_ts), max(event_ts))
    from inference_event_default
    having count(*) > 0
),

settled_day as (   -- every UTC day an inference settlement touches, whole days or not
    select distinct generate_series(lower(settled_period)::date,
                                    (upper(settled_period) - interval '1 microsecond')::date,
                                    interval '1 day')::date as day
    from settlement
    where settlement_type = 'inference'
),

a2 as (
    select 'A2', format('inference day %s is settled but has no partition and no archive row', d.day)
    from settled_day d
    where not exists (select 1 from pg_inherits    -- exists and is still attached
                      where inhrelid = to_regclass('inference_event_' || to_char(d.day, 'YYYYMMDD'))
                        and inhparent = 'inference_event'::regclass)
      and not exists (select 1 from inference_archive a where a.day = d.day)
)

select * from b1 union all select * from b2 union all select * from b3
union all select * from b4 union all select * from i14
union all select * from a1 union all select * from a2;

select check_id, detail from check_result order by check_id, detail;

select c.check_id, count(r.check_id) as violations,
       case when count(r.check_id) = 0 then 'PASS' else 'FAIL' end as result
from (values ('A1'), ('A2'), ('B1'), ('B2'), ('B3'), ('B4'), ('I14')) c(check_id)
left join check_result r using (check_id)
group by c.check_id order by c.check_id;
