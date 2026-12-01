-- Invariant tests for sql/schema.sql. Each bad write must fail with its rule's error; the valid chain must pass.
-- Runs in one transaction and rolls back, so it can rerun on the same database:
--   psql -v ON_ERROR_STOP=1 -d <db> -f sql/tests/invariants.sql
-- Times: trace day 0 = 2026-01-01 (a Thursday), so the selected week (days 109-115) starts Monday 2026-04-20.

\set ON_ERROR_STOP on
set client_min_messages = warning;
begin;

create temp table result (n serial, label text, ok boolean, detail text);

-- Run stmt; pass if it fails with an error containing fragment. Deferred checks (I10, I12) fire at
-- "set constraints all immediate". The subtransaction rolls back either way, so tests don't interact.
create function pg_temp.expect_error(label text, stmt text, fragment text) returns void language plpgsql as $$
begin
    begin
        execute stmt;
        set constraints all immediate;
        raise exception 'test-no-error';
    exception when others then
        if sqlerrm = 'test-no-error' then
            insert into result (label, ok, detail) values (label, false, 'statement succeeded');
        else
            insert into result (label, ok, detail) values (label, position(fragment in sqlerrm) > 0, sqlerrm);
        end if;
    end;
end $$;

-- Run stmt; pass if it succeeds (including deferred checks), then roll it back.
create function pg_temp.expect_ok(label text, stmt text) returns void language plpgsql as $$
begin
    begin
        execute stmt;
        set constraints all immediate;
        raise exception 'test-ok';
    exception when others then
        insert into result (label, ok, detail) values (label, sqlerrm = 'test-ok',
            case when sqlerrm = 'test-ok' then 'succeeded' else sqlerrm end);
    end;
end $$;


-- Valid chain ------------------------------------------------------------------------------
-- The Platform leases s1 to an owner, who re-leases three days to a renter; s2 runs two
-- Platform capacity leases back to back. Settlements cover a primary lease, the re-lease,
-- inference and the supply payment.

insert into party (party_id, party_type, name) overriding system value values
    (1, 'platform', 'the Platform'), (2, 'supplier', 'Supplier A'), (3, 'customer', 'Owner O'),
    (4, 'customer', 'Renter R'), (5, 'customer', 'Inference customer I');
insert into payment_instrument (instrument_id, party_id, valid_from, valid_to) overriding system value values
    (1, 3, '2026-01-01', null), (2, 4, '2026-01-01', null), (3, 3, '2026-01-01', '2026-02-01');
insert into supply_contract (contract_id, supplier_id, term, upfront_amount) overriding system value values
    (1, 2, '[2026-01-01, 2027-01-01)', 1000000);
insert into server (server_id, contract_id, cluster_id, gpu_spec, gpu_count) values
    ('s1', 1, 'c1', 'A100', 8), ('s2', 1, 'c1', 'A100', 8);

insert into hardware_event (event_id, server_id, event_ts, from_state, to_state, reason) overriding system value values
    (1, 's1', '2026-04-01', 'none', 'initializing', 'delivered'),
    (2, 's1', '2026-04-02', 'initializing', 'in_service', 'bring_up_ok'),
    (3, 's2', '2026-04-01', 'none', 'initializing', 'delivered'),
    (4, 's2', '2026-04-02', 'initializing', 'in_service', 'bring_up_ok');

-- Platform → owner, s1, 30 days fixed
insert into listing (listing_id, server_id, holder_id, offer_period, lease_type, price_per_min) overriding system value values
    (1, 's1', 1, '[2026-04-20, 2026-05-20)', 'fixed', 0.05);
insert into lease (lease_id, server_id, lessor_id, lessee_id, listing_id, payment_instrument_id,
                   level, lease_type, period, price_per_min) overriding system value values
    (1, 's1', 1, 3, 1, 1, 1, 'fixed', '[2026-04-20, 2026-05-20)', 0.05);
insert into access_grant (grant_id, lease_id, server_id, granted_at) overriding system value values
    (1, 1, 's1', '2026-04-20');
update lease set status = 'active' where lease_id = 1;

-- Owner → renter, s1: revoke, scrub (owner's minutes), grant
insert into listing (listing_id, server_id, holder_id, holder_lease_id, offer_period, lease_type, price_per_min) overriding system value values
    (2, 's1', 3, 1, '[2026-04-24, 2026-04-27)', 'fixed', 0.06);
update access_grant set revoked_at = '2026-04-24' where grant_id = 1;
insert into hardware_event (event_id, server_id, event_ts, from_state, to_state, reason) overriding system value values
    (5, 's1', '2026-04-24 00:00', 'in_service', 'scrubbing', 'tenant_change'),
    (6, 's1', '2026-04-24 00:30', 'scrubbing', 'in_service', 'scrub_ok');
insert into lease (lease_id, server_id, lessor_id, lessee_id, parent_lease_id, listing_id, payment_instrument_id,
                   level, lease_type, period, price_per_min, take_rate) overriding system value values
    (2, 's1', 3, 4, 1, 2, 2, 2, 'fixed', '[2026-04-24 00:30, 2026-04-27)', 0.06, 0.25);
insert into access_grant (grant_id, lease_id, server_id, scrub_event_id, granted_at) overriding system value values
    (2, 2, 's1', 6, '2026-04-24 00:30');
update lease set status = 'active' where lease_id = 2;

-- Platform capacity leases on s2 (inference), back to back
insert into lease (lease_id, server_id, lessor_id, lessee_id, level, lease_type, period, price_per_min) overriding system value values
    (3, 's2', 1, 1, 1, 'spot', '[2026-04-20, 2026-04-21)', 0);
insert into access_grant (grant_id, lease_id, server_id, granted_at) overriding system value values
    (3, 3, 's2', '2026-04-20');
update lease set status = 'active' where lease_id = 3;
update access_grant set revoked_at = '2026-04-21' where grant_id = 3;
update lease set status = 'ended', end_reason = 'term_end' where lease_id = 3;
insert into lease (lease_id, server_id, lessor_id, lessee_id, level, lease_type, period, price_per_min) overriding system value values
    (4, 's2', 1, 1, 1, 'spot', '[2026-04-21, 2026-04-22)', 0);

-- Settlements: re-lease day 1 (1,440 min × 0.06 = 86.40; 25% take), primary lease day 1 (take 0),
-- inference (charge = take), supply (nets to 0)
insert into settlement (settlement_id, settlement_type, lease_id, customer_id, contract_id, settled_period, billable_minutes) overriding system value values
    (1, 'lease', 2, null, null, '[2026-04-24 00:30, 2026-04-25 00:30)', 1440),
    (2, 'lease', 1, null, null, '[2026-04-20, 2026-04-21)', 1440),
    (3, 'inference', null, 5, null, '[2026-04-20, 2026-04-21)', null),
    (4, 'supply', null, null, 1, '[2026-01-01, 2027-01-01)', null);
insert into ledger_entry (entry_id, settlement_id, party_id, entry_type, amount) overriding system value values
    (1, 1, 4, 'charge', 86.40), (2, 1, 3, 'lessor_credit', 64.80), (3, 1, 1, 'take', 21.60),
    (4, 2, 3, 'charge', 72.00), (5, 2, 1, 'lessor_credit', 72.00),
    (6, 3, 5, 'charge', 10.00), (7, 3, 1, 'take', 10.00),
    (8, 4, 2, 'supply_payment', 1000000), (9, 4, 1, 'supply_payment', -1000000);

insert into inference_price (model, input_per_mtok, output_per_mtok) values ('llm-small', 0.10, 0.30);
insert into inference_event (event_ts, server_id, customer_id, model, input_tokens, output_tokens, latency_ms) values
    ('2026-04-20 01:00', 's2', 5, 'llm-small', 512, 128, 340);

-- The chain used explicit ids; move each identity sequence past them so generated ids don't collide.
do $$
declare t record;
begin
    for t in select table_name, column_name from information_schema.columns
             where table_schema = 'public' and is_identity = 'YES' and table_name <> 'inference_event' loop
        execute format('select setval(pg_get_serial_sequence(%L, %L), coalesce(max(%I), 0) + 100) from %I',
                       t.table_name, t.column_name, t.column_name, t.table_name);
    end loop;
end $$;

set constraints all immediate;   -- the valid chain's I10 checks fire here; a failure stops the script
set constraints all deferred;
insert into result (label, ok, detail) values ('valid chain', true, '15 tables populated');


-- Bad writes -------------------------------------------------------------------------------

select pg_temp.expect_error('I1  overlapping lease at the same level',
    $$insert into lease (server_id, lessor_id, lessee_id, level, lease_type, period, price_per_min)
      values ('s1', 1, 1, 1, 'spot', '[2026-05-01, 2026-05-02)', 0)$$,
    'i1_one_holder');

select pg_temp.expect_error('I2  parent shortened under its re-lease',
    $$update lease set period = '[2026-04-20, 2026-04-25)' where lease_id = 1$$,
    'I2:');

select pg_temp.expect_error('I2  lease past the contract term',
    $$insert into lease (server_id, lessor_id, lessee_id, level, lease_type, period, price_per_min)
      values ('s2', 1, 1, 1, 'spot', '[2026-12-31, 2027-01-02)', 0)$$,
    'I2:');

select pg_temp.expect_error('I3  level-2 lease with no parent',
    $$insert into lease (server_id, lessor_id, lessee_id, payment_instrument_id, level, lease_type, period, price_per_min)
      values ('s2', 3, 4, 2, 2, 'fixed', '[2026-05-01, 2026-05-02)', 0.06)$$,
    'i3_level_matches_parent');

select pg_temp.expect_error('I3  re-listing a spot lease',
    $$insert into listing (server_id, holder_id, holder_lease_id, offer_period, lease_type, price_per_min)
      values ('s2', 1, 4, '[2026-04-21 01:00, 2026-04-21 05:00)', 'fixed', 0.05)$$,
    'I3:');

select pg_temp.expect_error('I4  partial lease on an all-or-nothing listing',
    $$insert into listing (listing_id, server_id, holder_id, holder_lease_id, offer_period, lease_type, all_or_nothing, price_per_min)
        overriding system value values (3, 's1', 3, 1, '[2026-05-01, 2026-05-05)', 'fixed', true, 0.06);
      insert into lease (server_id, lessor_id, lessee_id, parent_lease_id, listing_id, payment_instrument_id,
                         level, lease_type, period, price_per_min, take_rate)
        values ('s1', 3, 4, 1, 3, 2, 2, 'fixed', '[2026-05-01, 2026-05-03)', 0.06, 0.25)$$,
    'I4:');

select pg_temp.expect_error('I5  grant after a revoke with no scrub',
    $$insert into access_grant (lease_id, server_id, granted_at) values (4, 's2', '2026-04-21')$$,
    'I5:');

select pg_temp.expect_error('I6  grant outside the lease period',
    $$insert into access_grant (lease_id, server_id, granted_at) values (4, 's2', '2026-04-23')$$,
    'I6:');

select pg_temp.expect_error('I6  ending a lease with access still open',
    $$update lease set status = 'ended', end_reason = 'term_end' where lease_id = 2$$,
    'I6:');

select pg_temp.expect_error('I7  transition not in the table',
    $$insert into hardware_event (server_id, event_ts, from_state, to_state, reason)
      values ('s1', '2026-05-01', 'in_service', 'initializing', 'repaired')$$,
    'i7_allowed_transition');

select pg_temp.expect_error('I7  from_state is not the current state',
    $$insert into hardware_event (server_id, event_ts, from_state, to_state, reason)
      values ('s1', '2026-05-01', 'maintenance', 'in_service', 'repaired')$$,
    'I7:');

select pg_temp.expect_error('I7  manual decommission from in service',
    $$insert into hardware_event (server_id, event_ts, from_state, to_state, reason)
      values ('s1', '2026-05-01', 'in_service', 'decommissioned', 'manual')$$,
    'I7:');

select pg_temp.expect_error('I8  decommission under an active lease',
    $$insert into hardware_event (server_id, event_ts, from_state, to_state, reason) values
        ('s1', '2026-04-26 00:00', 'in_service', 'maintenance', 'unplanned'),
        ('s1', '2026-04-26 01:00', 'maintenance', 'decommissioned', 'manual')$$,
    'I8:');

select pg_temp.expect_error('I9  update a ledger entry',
    $$update ledger_entry set amount = 0.01 where entry_id = 1$$,
    'append-only: ledger_entry');

select pg_temp.expect_error('I9  delete a ledger entry',
    $$delete from ledger_entry where entry_id = 1$$,
    'append-only: ledger_entry');

select pg_temp.expect_error('I9  reversal that does not negate exactly',
    $$insert into ledger_entry (settlement_id, party_id, entry_type, amount, reverses_entry_id)
      values (1, 4, 'charge', -50, 1)$$,
    'I9:');

select pg_temp.expect_error('I10 settlement missing its take',
    $$insert into settlement (settlement_id, settlement_type, lease_id, settled_period, billable_minutes)
        overriding system value values (10, 'lease', 2, '[2026-04-25 00:30, 2026-04-26 00:30)', 1440);
      insert into ledger_entry (settlement_id, party_id, entry_type, amount) values
        (10, 4, 'charge', 86.40), (10, 3, 'lessor_credit', 64.80)$$,
    'I10:');

select pg_temp.expect_error('I11 overlapping settlement for the same lease',
    $$insert into settlement (settlement_type, lease_id, settled_period, billable_minutes)
      values ('lease', 2, '[2026-04-25 00:00, 2026-04-25 12:00)', 720)$$,
    'i11_lease_once');

select pg_temp.expect_error('I12 refund larger than the charge',
    $$insert into settlement (settlement_id, settlement_type, kind, lease_id, settled_period, billable_minutes)
        overriding system value values (11, 'lease', 'refund', 2, '[2026-04-24 00:30, 2026-04-25 00:30)', 1440);
      insert into ledger_entry (settlement_id, party_id, entry_type, amount) values
        (11, 4, 'charge', -100), (11, 3, 'lessor_credit', -75), (11, 1, 'take', -25)$$,
    'I12:');

select pg_temp.expect_error('I13 payment instrument of another party',
    $$insert into listing (listing_id, server_id, holder_id, offer_period, lease_type, price_per_min)
        overriding system value values (4, 's2', 1, '[2026-05-01, 2026-05-10)', 'fixed', 0.05);
      insert into lease (server_id, lessor_id, lessee_id, listing_id, payment_instrument_id, level, lease_type, period, price_per_min)
        values ('s2', 1, 3, 4, 2, 1, 'fixed', '[2026-05-01, 2026-05-10)', 0.05)$$,
    'I13:');

select pg_temp.expect_error('I13 expired payment instrument',
    $$insert into listing (listing_id, server_id, holder_id, offer_period, lease_type, price_per_min)
        overriding system value values (4, 's2', 1, '[2026-05-01, 2026-05-10)', 'fixed', 0.05);
      insert into lease (server_id, lessor_id, lessee_id, listing_id, payment_instrument_id, level, lease_type, period, price_per_min)
        values ('s2', 1, 3, 4, 3, 1, 'fixed', '[2026-05-01, 2026-05-10)', 0.05)$$,
    'I13:');


-- Good writes that border the rules ---------------------------------------------------------

select pg_temp.expect_ok('ok  partial refund within the charge',
    $$insert into settlement (settlement_id, settlement_type, kind, lease_id, settled_period, billable_minutes)
        overriding system value values (12, 'lease', 'refund', 2, '[2026-04-24 00:30, 2026-04-24 01:30)', 60);
      insert into ledger_entry (settlement_id, party_id, entry_type, amount) values
        (12, 4, 'charge', -3.60), (12, 3, 'lessor_credit', -2.70), (12, 1, 'take', -0.90)$$);

select pg_temp.expect_ok('ok  exact reversal of a full settlement',
    $$insert into ledger_entry (settlement_id, party_id, entry_type, amount, reverses_entry_id) values
        (1, 4, 'charge', -86.40, 1), (1, 3, 'lessor_credit', -64.80, 2), (1, 1, 'take', -21.60, 3)$$);

select pg_temp.expect_ok('ok  adjacent lease at the same level',
    $$insert into lease (server_id, lessor_id, lessee_id, level, lease_type, period, price_per_min)
      values ('s2', 1, 1, 1, 'spot', '[2026-04-22, 2026-04-23)', 0)$$);

select pg_temp.expect_ok('ok  owner gets access back after the renter, with a scrub',
    $$update access_grant set revoked_at = '2026-04-27' where grant_id = 2;
      update lease set status = 'ended', end_reason = 'term_end' where lease_id = 2;
      insert into hardware_event (event_id, server_id, event_ts, from_state, to_state, reason) overriding system value values
        (7, 's1', '2026-04-27 00:00', 'in_service', 'scrubbing', 'tenant_change'),
        (8, 's1', '2026-04-27 00:30', 'scrubbing', 'in_service', 'scrub_ok');
      insert into access_grant (lease_id, server_id, scrub_event_id, granted_at) values (1, 's1', 8, '2026-04-27 00:30')$$);


select label, case when ok then 'PASS' else 'FAIL' end as result, left(detail, 110) as detail
from result order by n;
select count(*) filter (where ok) as passed, count(*) filter (where not ok) as failed from result;

rollback;
