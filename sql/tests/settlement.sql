-- Settlement tests: the contract for settle_lease(), refund_lease() and settle_inference().
-- The fixture is story 2 from docs/releasing-prototype/stories.md (a re-lease with six hours of
-- unplanned maintenance), so the amounts asserted here are the ones the deck shows.
-- Runs in one transaction and rolls back, so it can rerun on the same database:
--   psql -v ON_ERROR_STOP=1 -d <db> -f sql/tests/settlement.sql
--
-- The functions under test:
--   settle_lease(lease_id, period tstzrange) -> settlement_id
--       Charges the lease for the part of `period` inside its lease period. Billable minutes are lease
--       minutes minus out-of-service minutes recorded so far (a scrub inside the lease is billable).
--       Legs: charge to the lessee; a primary lease credits the lessor in full; a re-lease credits the
--       lessor (1 - take_rate) and the Platform the take. Returns null for a price-0 capacity lease.
--       Fixed leases are settled per day in advance; spot leases once, in arrears.
--   refund_lease(lease_id, period tstzrange) -> settlement_id
--       Refunds out-of-service minutes inside `period` and the lease period, as a refund settlement with
--       the same split, negative. Returns null when there is nothing to refund.
--   settle_inference(customer_id, period tstzrange) -> settlement_id
--       Charges the customer for tokens in `period` at inference_price; the take equals the charge.
--       Returns null when the customer has no events in the period.

\set ON_ERROR_STOP on
set client_min_messages = warning;
begin;

create temp table result (n serial, label text, ok boolean, detail text);

-- Record a check. A test that errors (a missing function, a broken rule) records FAIL with the error
-- instead of stopping the file, so the whole contract shows up red before the functions exist.
create function pg_temp.check(label text, query text, expected text) returns void language plpgsql as $$
declare
    actual text;
begin
    begin
        execute query into actual;
        insert into result (label, ok, detail) values (label, actual is not distinct from expected,
            format('expected %s, got %s', coalesce(expected, 'null'), coalesce(actual, 'null')));
    exception when others then
        insert into result (label, ok, detail) values (label, false, sqlerrm);
    end;
end $$;

-- Run stmt and keep its effect; record FAIL with the error if it fails (e.g. before the functions exist).
create function pg_temp.run(label text, stmt text) returns void language plpgsql as $$
begin
    begin
        execute stmt;
        insert into result (label, ok, detail) values (label, true, 'ran');
    exception when others then
        insert into result (label, ok, detail) values (label, false, sqlerrm);
    end;
end $$;

-- Run stmt; pass if it fails with an error containing fragment. Rolls back either way.
create function pg_temp.expect_error(label text, stmt text, fragment text) returns void language plpgsql as $$
begin
    begin
        execute stmt;
        set constraints all immediate;
        raise exception 'test-no-error';
    exception when others then
        insert into result (label, ok, detail) values (label,
            sqlerrm <> 'test-no-error' and position(fragment in sqlerrm) > 0, sqlerrm);
    end;
end $$;

-- The legs of one settlement as "charge|lessor_credit|take" at 4 decimals, for compact assertions.
create function pg_temp.legs(sid bigint) returns text language sql as $$
    select concat_ws('|',
        coalesce(sum(amount) filter (where entry_type = 'charge'), 0)::numeric(14,4),
        coalesce(sum(amount) filter (where entry_type = 'lessor_credit'), 0)::numeric(14,4),
        coalesce(sum(amount) filter (where entry_type = 'take'), 0)::numeric(14,4))
    from ledger_entry where settlement_id = sid
$$;

-- A settlement's billable minutes. A function, so it reads after the call that created the row:
-- a plain subquery would read with the statement's earlier snapshot and miss it.
create function pg_temp.billable(sid bigint) returns numeric language sql as $$
    select billable_minutes from settlement where settlement_id = sid
$$;


-- Fixture: story 2 on server S6, plus server s2 for a spot lease, a capacity lease and inference ----

insert into party (party_id, party_type, name) overriding system value values
    (1, 'platform', 'the Platform'), (2, 'supplier', 'Supplier A'), (3, 'customer', 'Owner P'),
    (4, 'customer', 'Renter S'), (5, 'customer', 'Inference customer I');
insert into payment_instrument (instrument_id, party_id, valid_from, valid_to) overriding system value values
    (1, 3, '2026-01-01', null), (2, 4, '2026-01-01', null);
insert into supply_contract (contract_id, supplier_id, term, upfront_amount) overriding system value values
    (1, 2, '[2026-01-01, 2027-01-01)', 1000000);
insert into server (server_id, contract_id, cluster_id, gpu_spec, gpu_count) values
    ('S6', 1, 'c1', 'A100', 8), ('s2', 1, 'c1', 'A100', 8);
insert into hardware_event (server_id, event_ts, from_state, to_state, reason) values
    ('S6',  '2026-04-01', 'none', 'initializing', 'delivered'),
    ('S6',  '2026-04-02', 'initializing', 'in_service', 'bring_up_ok'),
    ('s2', '2026-04-01', 'none', 'initializing', 'delivered'),
    ('s2', '2026-04-02', 'initializing', 'in_service', 'bring_up_ok');

-- Owner P: primary fixed lease on S6 for the week
insert into listing (listing_id, server_id, holder_id, offer_period, lease_type, price_per_min) overriding system value values
    (1, 'S6', 1, '[2026-04-20, 2026-04-27)', 'fixed', 0.05);
insert into lease (lease_id, server_id, lessor_id, lessee_id, listing_id, payment_instrument_id,
                   level, lease_type, period, price_per_min) overriding system value values
    (1, 'S6', 1, 3, 1, 1, 1, 'fixed', '[2026-04-20, 2026-04-27)', 0.05);
insert into access_grant (grant_id, lease_id, server_id, granted_at) overriding system value values (1, 1, 'S6', '2026-04-20');
update lease set status = 'active' where lease_id = 1;

-- P lists the idle days; Renter S takes most of them: revoke P, scrub (P's minutes), grant S
insert into listing (listing_id, server_id, holder_id, holder_lease_id, offer_period, lease_type, price_per_min) overriding system value values
    (2, 'S6', 3, 1, '[2026-04-22, 2026-04-27)', 'fixed', 0.05);
insert into lease (lease_id, server_id, lessor_id, lessee_id, parent_lease_id, listing_id, payment_instrument_id,
                   level, lease_type, period, price_per_min, take_rate) overriding system value values
    (2, 'S6', 3, 4, 1, 2, 2, 2, 'fixed', '[2026-04-22 00:30, 2026-04-26 00:00)', 0.05, 0.25);
update access_grant set revoked_at = '2026-04-22 00:00' where grant_id = 1;
insert into hardware_event (event_id, server_id, event_ts, from_state, to_state, reason) overriding system value values
    (101, 'S6', '2026-04-22 00:00', 'in_service', 'scrubbing', 'tenant_change'),
    (102, 'S6', '2026-04-22 00:30', 'scrubbing', 'in_service', 'scrub_ok');
insert into access_grant (grant_id, lease_id, server_id, scrub_event_id, granted_at) overriding system value values
    (2, 2, 'S6', 102, '2026-04-22 00:30');
update lease set status = 'active' where lease_id = 2;

-- s2: a spot lease to Renter S on Monday, ended by the renter; a Platform capacity lease after it
insert into listing (listing_id, server_id, holder_id, offer_period, lease_type, price_per_min) overriding system value values
    (3, 's2', 1, '[2026-04-20, 2026-04-21)', 'spot', 0.04);
insert into lease (lease_id, server_id, lessor_id, lessee_id, listing_id, payment_instrument_id,
                   level, lease_type, period, price_per_min) overriding system value values
    (3, 's2', 1, 4, 3, 2, 1, 'spot', '[2026-04-20, 2026-04-21)', 0.04);
update lease set status = 'active' where lease_id = 3;
insert into lease (lease_id, server_id, lessor_id, lessee_id, level, lease_type, period, price_per_min) overriding system value values
    (4, 's2', 1, 1, 1, 'spot', '[2026-04-21, 2026-04-27)', 0);
update lease set status = 'active' where lease_id = 4;

-- Token prices per million (normally reference data; fixed here so the amounts are exact).
-- inference_price comes with the settlement functions, so loading it is itself a check.
select pg_temp.run('fixture: inference prices and events load', $$
    insert into inference_price (model, input_per_mtok, output_per_mtok) values
        ('genai', 0.50, 1.50), ('embedding', 0.10, 0);
    insert into inference_event (event_ts, server_id, customer_id, model, input_tokens, output_tokens, latency_ms) values
        ('2026-04-21 10:00', 's2', 5, 'genai',     600000, 100000, 800),
        ('2026-04-21 11:00', 's2', 5, 'genai',     400000, 100000, 900),
        ('2026-04-21 12:00', 's2', 5, 'embedding', 2000000,     0,  40),
        ('2026-04-22 09:00', 's2', 5, 'genai',     100000,      0, 700)   -- the next day: not in Tuesday's settlement
$$);


-- Fixed leases, charged per day in advance -----------------------------------------------------

select pg_temp.check('primary: a full day is 1440 billable minutes',
    $$select pg_temp.billable(settle_lease(1, '[2026-04-20, 2026-04-21)'))$$, '1440');
select pg_temp.check('primary: 72.00 charge, all credited to the Platform, no take',
    $$select pg_temp.legs(max(settlement_id)) from settlement where lease_id = 1$$, '72.0000|72.0000|0.0000');
select pg_temp.check('primary: legs go to P and the Platform',
    $$select string_agg(entry_type || ':' || party_id, ',' order by entry_type) from ledger_entry
      where settlement_id = (select max(settlement_id) from settlement where lease_id = 1)$$, 'charge:3,lessor_credit:1');

select pg_temp.check('primary: the handover scrub inside P''s lease is billable to P',
    $$select pg_temp.billable(settle_lease(1, '[2026-04-22, 2026-04-23)'))$$, '1440');

select pg_temp.check('re-lease: the first day is clipped to the lease, 1410 minutes',
    $$select pg_temp.billable(settle_lease(2, '[2026-04-22, 2026-04-23)'))$$, '1410');
select pg_temp.check('re-lease: 70.50 charge splits into 52.875 to P and 17.625 take',
    $$select pg_temp.legs(max(settlement_id)) from settlement where lease_id = 2$$, '70.5000|52.8750|17.6250');
select pg_temp.check('re-lease: legs go to S, P and the Platform',
    $$select string_agg(entry_type || ':' || party_id, ',' order by entry_type) from ledger_entry
      where settlement_id = (select max(settlement_id) from settlement where lease_id = 2)$$, 'charge:4,lessor_credit:3,take:1');

select pg_temp.check('re-lease: Friday, charged in advance, before the maintenance',
    $$select pg_temp.legs(settle_lease(2, '[2026-04-24, 2026-04-25)'))$$, '72.0000|54.0000|18.0000');
select pg_temp.check('primary: Friday, charged in advance',
    $$select pg_temp.legs(settle_lease(1, '[2026-04-24, 2026-04-25)'))$$, '72.0000|72.0000|0.0000');

select pg_temp.expect_error('I11 settling the same day twice',
    $$select settle_lease(2, '[2026-04-24, 2026-04-25)')$$, 'i11_lease_once');


-- Six hours of unplanned maintenance on Friday, refunded --------------------------------------

insert into hardware_event (server_id, event_ts, from_state, to_state, reason) values
    ('S6', '2026-04-24 08:00', 'in_service', 'maintenance', 'unplanned'),
    ('S6', '2026-04-24 14:00', 'maintenance', 'in_service', 'repaired');

select pg_temp.check('refund: S gets back the 360 lost minutes',
    $$select pg_temp.billable(refund_lease(2, '[2026-04-24, 2026-04-25)'))$$, '360');
select pg_temp.check('refund: S -18.00, P loses 13.50 credit, the Platform 4.50 take',
    $$select pg_temp.legs(max(settlement_id)) from settlement where lease_id = 2 and kind = 'refund'$$, '-18.0000|-13.5000|-4.5000');
select pg_temp.check('refund: P is refunded P''s own charge for the same minutes',
    $$select pg_temp.legs(refund_lease(1, '[2026-04-24, 2026-04-25)'))$$, '-18.0000|-18.0000|0.0000');
select pg_temp.check('refund: the refund covers the maintenance window only',
    $$select settled_period::text from settlement where lease_id = 1 and kind = 'refund'$$,
    '["2026-04-24 08:00:00+00","2026-04-24 14:00:00+00")');
select pg_temp.check('refund: nothing to refund on a day without maintenance',
    $$select refund_lease(2, '[2026-04-23, 2026-04-24)')::text$$, null);
select pg_temp.check('refund: asking again posts nothing, since nothing is owed',
    $$select refund_lease(2, '[2026-04-24, 2026-04-25)')::text$$, null);


-- Story 2's week, end to end -------------------------------------------------------------------

select pg_temp.run('week: settle the remaining days of P and S', $$
    select settle_lease(2, d) from unnest(array[tstzrange('2026-04-23', '2026-04-24'), tstzrange('2026-04-25', '2026-04-26')]) d;
    select settle_lease(1, d) from unnest(array[tstzrange('2026-04-21', '2026-04-22'), tstzrange('2026-04-23', '2026-04-24'),
                                               tstzrange('2026-04-25', '2026-04-26'), tstzrange('2026-04-26', '2026-04-27')]) d
$$);

select pg_temp.check('week: S pays 286.50 - 18.00 = 268.50',
    $$select sum(amount)::numeric(14,2)::text from ledger_entry where party_id = 4 and entry_type = 'charge'
        and settlement_id in (select settlement_id from settlement where lease_id = 2)$$, '268.50');
select pg_temp.check('week: P pays 504.00 - 18.00 = 486.00',
    $$select sum(amount)::numeric(14,2)::text from ledger_entry where party_id = 3 and entry_type = 'charge'$$, '486.00');
select pg_temp.check('week: P is credited 214.875 - 13.50 = 201.375',
    $$select sum(amount)::numeric(14,4)::text from ledger_entry where party_id = 3 and entry_type = 'lessor_credit'$$, '201.3750');
select pg_temp.check('week: the Platform nets 486.00 + 71.625 - 4.50 = 553.125 from S6',
    $$select sum(amount)::numeric(14,4)::text from ledger_entry e join settlement s using (settlement_id)
      where e.party_id = 1 and s.lease_id in (1, 2)$$, '553.1250');
select pg_temp.run('week: every settlement balances (I10)', 'set constraints all immediate; set constraints all deferred');


-- Spot leases, charged once in arrears ---------------------------------------------------------

insert into hardware_event (server_id, event_ts, from_state, to_state, reason) values
    ('s2', '2026-04-20 10:00', 'in_service', 'maintenance', 'unplanned'),
    ('s2', '2026-04-20 11:00', 'maintenance', 'in_service', 'repaired');
update lease set status = 'ended', end_reason = 'lessee_terminated' where lease_id = 3;

select pg_temp.check('spot: in arrears, the maintenance hour is never charged',
    $$select pg_temp.billable(settle_lease(3, '[2026-04-20, 2026-04-21)'))$$, '1380');
select pg_temp.check('spot: 1380 minutes at 0.04 = 55.20, credited to the Platform',
    $$select pg_temp.legs(max(settlement_id)) from settlement where lease_id = 3$$, '55.2000|55.2000|0.0000');
select pg_temp.check('spot: nothing left to refund',
    $$select refund_lease(3, '[2026-04-20, 2026-04-21)')::text$$, null);

select pg_temp.check('capacity lease: price 0 posts no settlement',
    $$select coalesce(settle_lease(4, '[2026-04-21, 2026-04-22)')::text, 'none')
        || ':' || (select count(*) from settlement where lease_id = 4)$$, 'none:0');


-- Inference, charged per token -----------------------------------------------------------------

select pg_temp.check('inference: 1.0M genai input 0.50 + 0.2M output 0.30 + 2.0M embedding 0.20 = 1.00, take = charge',
    $$select pg_temp.legs(settle_inference(5, '[2026-04-21, 2026-04-22)'))$$, '1.0000|0.0000|1.0000');
select pg_temp.check('inference: legs go to the customer and the Platform',
    $$select string_agg(entry_type || ':' || party_id, ',' order by entry_type) from ledger_entry
      where settlement_id = (select max(settlement_id) from settlement where customer_id = 5)$$, 'charge:5,take:1');
select pg_temp.check('inference: no events, no settlement',
    $$select settle_inference(5, '[2026-04-25, 2026-04-26)')::text$$, null);
select pg_temp.expect_error('I11 settling the same inference day twice',
    $$select settle_inference(5, '[2026-04-21, 2026-04-22)')$$, 'i11_inference_once');


select label, case when ok then 'PASS' else 'FAIL' end as result, left(detail, 110) as detail
from result order by n;
select count(*) filter (where ok) as passed, count(*) filter (where not ok) as failed from result;

rollback;
