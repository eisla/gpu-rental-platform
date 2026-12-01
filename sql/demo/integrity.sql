-- Integrity, live: after the demo (sql/demo/story2.sql), six bad writes against its state. Each must be
-- refused by the database with its rule's error; psql prints each ERROR and carries on.
--   psql -b -d gpu_demo -f sql/demo/integrity.sql
-- Headers go to stderr (\warn) and -b echoes each failed statement there too, so the header, the error
-- and the statement stay in order in a transcript of stdout and stderr together.
-- I1 and I11 are exclusion constraints, so their errors name the constraint (i1_one_holder,
-- i11_lease_once); the others name the rule.

\set ON_ERROR_STOP off
set client_min_messages = warning;
set time zone 'UTC';

\warn
\warn == Setup (accepted): the Platform lists S6 for 04-27 and Renter S takes it
insert into listing (listing_id, server_id, holder_id, holder_lease_id, offer_period, lease_type, price_per_min)
overriding system value values (10, 'S6', 1, null, '[2026-04-27, 2026-04-28)', 'fixed', 0.05);
insert into lease (lease_id, server_id, lessor_id, lessee_id, parent_lease_id, listing_id, payment_instrument_id,
                   level, lease_type, period, price_per_min, take_rate)
overriding system value values (10, 'S6', 1, 4, null, 10, 2, 1, 'fixed', '[2026-04-27, 2026-04-28)', 0.05, 0);

\warn
\warn == I1: a second holder. The Platform tries to take S6 for itself while Owner P holds it
insert into lease (server_id, lessor_id, lessee_id, level, lease_type, period, price_per_min)
values ('S6', 1, 1, 1, 'fixed', '[2026-04-23, 2026-04-24)', 0);

\warn
\warn == I5: access without a scrub. S gets credentials for 04-27 straight after those of P were revoked
insert into access_grant (lease_id, server_id, scrub_event_id, granted_at) values (10, 'S6', null, '2026-04-27 00:00');

\warn
\warn == I7: an illegal hardware move. Decommission S6 from service without the contract ending
insert into hardware_event (server_id, event_ts, from_state, to_state, reason)
values ('S6', '2026-04-28 00:00', 'in_service', 'decommissioned', 'manual');

\warn
\warn == I10: an unbalanced settlement. Charge S 10.00 with no matching credit or take
with s as (insert into settlement (settlement_type, customer_id, settled_period)
           values ('inference', 4, '[2026-04-27, 2026-04-28)') returning settlement_id)
insert into ledger_entry (settlement_id, party_id, entry_type, amount) select settlement_id, 4, 'charge', 10 from s;

\warn
\warn == I11: settling twice. Charge the lease of P for 04-20 again
select settle_lease(1, '[2026-04-20, 2026-04-21)');

\warn
\warn == Append-only: edit a posted ledger entry
update ledger_entry set amount = 0 where entry_id = 1;
