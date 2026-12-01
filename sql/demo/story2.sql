-- The demo: story 2, maintenance during a re-lease (docs/releasing-prototype/stories.md), on a fresh
-- database with only the schema and story 2's parties, contract and server S6. Each numbered step is a
-- write, then the query that shows its effect. The writes are the generated week's for S6, in order.
-- Ends with the closing check: every settlement and total equals the stories doc.
--   createdb gpu_demo && psql -d gpu_demo -f sql/schema.sql
--   psql -v ON_ERROR_STOP=1 -e -d gpu_demo -f sql/demo/story2.sql      (-e echoes each statement)
-- Then sql/demo/integrity.sql tries six bad writes against the state this leaves.

\set ON_ERROR_STOP on
set client_min_messages = warning;
set time zone 'UTC';

-- Each settlement with its legs: what the ledger says after each step.
create temp view legs as
select s.settlement_id, p.name as lessee, s.kind, s.settled_period, s.billable_minutes as minutes,
       sum(e.amount) filter (where e.entry_type = 'charge') as charge,
       sum(e.amount) filter (where e.entry_type = 'lessor_credit') as lessor_credit,
       coalesce(sum(e.amount) filter (where e.entry_type = 'take'), 0) as platform_take
from settlement s
join lease l using (lease_id)
join party p on p.party_id = l.lessee_id
join ledger_entry e using (settlement_id)
group by 1, 2, 3, 4, 5;

\echo
\echo == 0. The cast: the Platform, a supplier, Owner P, Renter S; server S6, delivered and in service
insert into party (party_id, party_type, name) overriding system value values
    (1, 'platform', 'the Platform'), (2, 'supplier', 'Supplier A'), (3, 'customer', 'Owner P'), (4, 'customer', 'Renter S');
insert into payment_instrument (instrument_id, party_id, valid_from) overriding system value values
    (1, 3, '2026-01-01'), (2, 4, '2026-01-01');
insert into supply_contract (contract_id, supplier_id, term, upfront_amount) overriding system value values
    (1, 2, '[2026-01-01, 2027-01-01)', 1000000);
insert into server (server_id, contract_id, cluster_id, gpu_spec, gpu_count, available_from) values
    ('S6', 1, 'c1', 'A100', 8, '2026-04-02');
insert into hardware_event (event_id, server_id, event_ts, from_state, to_state, reason) overriding system value values
    (1, 'S6', '2026-04-01 00:00', 'none', 'initializing', 'delivered'),
    (2, 'S6', '2026-04-02 00:00', 'initializing', 'in_service', 'bring_up_ok');
select * from server_state;

\echo
\echo == 1. List and take: the Platform lists S6 for the week at 0.05 a minute; Owner P takes it
insert into listing (listing_id, server_id, holder_id, holder_lease_id, offer_period, lease_type, price_per_min)
overriding system value values (1, 'S6', 1, null, '[2026-04-20, 2026-04-27)', 'fixed', 0.05);
insert into lease (lease_id, server_id, lessor_id, lessee_id, parent_lease_id, listing_id, payment_instrument_id,
                   level, lease_type, period, price_per_min, take_rate)
overriding system value values (1, 'S6', 1, 3, null, 1, 1, 1, 'fixed', '[2026-04-20, 2026-04-27)', 0.05, 0);
select listing_id, status from listing;

\echo
\echo == 2. Hand over and settle: P gets access, the lease goes active, fixed leases are charged daily in advance
insert into access_grant (grant_id, lease_id, server_id, scrub_event_id, granted_at) overriding system value values
    (1, 1, 'S6', null, '2026-04-20 00:00');
update lease set status = 'active' where lease_id = 1;
select settle_lease(1, '[2026-04-20, 2026-04-21)');
select settle_lease(1, '[2026-04-21, 2026-04-22)');
select * from legs order by settlement_id;

\echo
\echo == 3. Re-list: the workload of P ends; P lists the rest of the week
insert into listing (listing_id, server_id, holder_id, holder_lease_id, offer_period, lease_type, price_per_min)
overriding system value values (2, 'S6', 3, 1, '[2026-04-22, 2026-04-27)', 'fixed', 0.05);
select listing_id, holder_id, offer_period, status from listing order by 1;

\echo
\echo == 4. Re-lease: Renter S takes [04-22 00:30, 04-26 00:00); the Platform takes 25%
insert into lease (lease_id, server_id, lessor_id, lessee_id, parent_lease_id, listing_id, payment_instrument_id,
                   level, lease_type, period, price_per_min, take_rate)
overriding system value values (2, 'S6', 3, 4, 1, 2, 2, 2, 'fixed', '[2026-04-22 00:30, 2026-04-26 00:00)', 0.05, 0.25);
select lease_id, lessor_id, lessee_id, level, period, take_rate, status from lease order by 1;
select listing_id, status from listing order by 1;
select settle_lease(1, '[2026-04-22, 2026-04-23)');

\echo
\echo == 5. Revoke, scrub, grant: P loses access at midnight, S6 is scrubbed for 30 minutes, then S gets access
update access_grant set revoked_at = '2026-04-22 00:00' where grant_id = 1;
insert into hardware_event (event_id, server_id, event_ts, from_state, to_state, reason) overriding system value values
    (3, 'S6', '2026-04-22 00:00', 'in_service', 'scrubbing', 'tenant_change'),
    (4, 'S6', '2026-04-22 00:30', 'scrubbing', 'in_service', 'scrub_ok');
insert into access_grant (grant_id, lease_id, server_id, scrub_event_id, granted_at) overriding system value values
    (2, 2, 'S6', 4, '2026-04-22 00:30');
select grant_id, lease_id, scrub_event_id, granted_at, revoked_at from access_grant order by 1;

\echo
\echo == 6. Settle the re-lease: S pays 70.50 for 1,410 minutes; P is credited 52.875, the Platform takes 17.625
update lease set status = 'active' where lease_id = 2;
select settle_lease(2, '[2026-04-22, 2026-04-23)');
select * from legs where lessee = 'Renter S';

\echo
\echo == 7. Two more days; P replaces a card on 04-23
select settle_lease(1, '[2026-04-23, 2026-04-24)');
select settle_lease(2, '[2026-04-23, 2026-04-24)');
insert into payment_instrument (instrument_id, party_id, valid_from) overriding system value values (3, 3, '2026-04-23');
update payment_instrument set valid_to = '2026-04-23' where instrument_id = 1;
select settle_lease(1, '[2026-04-24, 2026-04-25)');
select settle_lease(2, '[2026-04-24, 2026-04-25)');

\echo
\echo == 8. Maintenance: S6 fails at 08:00 on 04-24 and is repaired at 14:00
insert into hardware_event (event_id, server_id, event_ts, from_state, to_state, reason) overriding system value values
    (5, 'S6', '2026-04-24 08:00', 'in_service', 'maintenance', 'unplanned'),
    (6, 'S6', '2026-04-24 14:00', 'maintenance', 'in_service', 'repaired');
select state, during from hardware_interval where during && '[2026-04-24, 2026-04-25)' order by during;

\echo
\echo == 9. Refund: S gets back the 360 lost minutes; P gets back the charge of P for them and loses the credit S paid
select refund_lease(2, '[2026-04-24 08:00, 2026-04-24 14:00)');
select refund_lease(1, '[2026-04-24 08:00, 2026-04-24 14:00)');
select * from legs where kind = 'refund' order by settlement_id;

\echo
\echo == 10. The rest of the week: the lease of S ends at term; revoke S, scrub, give S6 back to P; the lease of P ends
select settle_lease(1, '[2026-04-25, 2026-04-26)');
select settle_lease(2, '[2026-04-25, 2026-04-26)');
select settle_lease(1, '[2026-04-26, 2026-04-27)');
update access_grant set revoked_at = '2026-04-26 00:00' where grant_id = 2;
update lease set status = 'ended', end_reason = 'term_end' where lease_id = 2;
insert into hardware_event (event_id, server_id, event_ts, from_state, to_state, reason) overriding system value values
    (7, 'S6', '2026-04-26 00:00', 'in_service', 'scrubbing', 'tenant_change'),
    (8, 'S6', '2026-04-26 00:30', 'scrubbing', 'in_service', 'scrub_ok');
insert into access_grant (grant_id, lease_id, server_id, scrub_event_id, granted_at) overriding system value values
    (3, 1, 'S6', 8, '2026-04-26 00:30');
update access_grant set revoked_at = '2026-04-27 00:00' where grant_id = 3;
update lease set status = 'ended', end_reason = 'term_end' where lease_id = 1;
select lease_id, status, end_reason from lease order by 1;

\echo
\echo == 11. Invoice: each April invoice is the sum of the charge entries of its customer, refunds included
begin;
insert into invoice (party_id, payment_instrument_id, billing_month, total)
select e.party_id, (select max(instrument_id) from payment_instrument i where i.party_id = e.party_id and i.valid_to is null),
       '[2026-04-01, 2026-05-01)', 0
from ledger_entry e join party p using (party_id)
where e.entry_type = 'charge' and p.party_type = 'customer'
group by e.party_id;
insert into invoice_line (invoice_id, entry_id)
select i.invoice_id, e.entry_id from invoice i join ledger_entry e on e.party_id = i.party_id and e.entry_type = 'charge';
update invoice i set total = s.total
from (select l.invoice_id, sum(e.amount) as total from invoice_line l join ledger_entry e using (entry_id) group by 1) s
where i.invoice_id = s.invoice_id;
commit;
select p.name, i.billing_month, i.payment_instrument_id, i.total from invoice i join party p using (party_id) order by 1;

-- Move each identity sequence past the explicit ids above, so integrity.sql's rows get fresh ids.
select setval(pg_get_serial_sequence(table_name, column_name), 1000, false)
from information_schema.columns where table_schema = 'public' and is_identity = 'YES'
  and table_name in ('party', 'payment_instrument', 'supply_contract', 'listing', 'lease', 'access_grant', 'hardware_event') \g /dev/null

\echo
\echo == 12. Closing check: every settlement and total equals docs/releasing-prototype/stories.md
\ir story2_check.sql
