-- Seed, part 2: the week's changes, run only after the DMS task is in CDC.
--   psql -v ON_ERROR_STOP=1 -d gpu_rental -f sql/seed/scenario.sql
-- Each numbered block is one transaction, in business-time order. No row changes twice inside one
-- transaction: DMS stamps every change with its transaction's commit time, and two versions of a
-- row with the same commit_ts would leave the SCD2 order ambiguous.
--
-- Versions this produces, per SCD2 entity (full load = v1):
--   lease         1: pending > active                2: pending > active > ended
--                 3: pending > active > shortened > ended (lessee_terminated)
--                 4: pending > active > recall notice > shortened > ended (lessor_recalled)
--                 5: pending > cancelled             6: pending (full load) > active > ended
--                 7: pending > active > ended
--   listing       1, 2, 5, 6, 7: open > taken        3: open > withdrawn   4: open > expired
--   access_grant  1-4: granted > revoked             5: granted
--   party         4: renamed
--   invoice       1-4: drafted (total 0) > finalized (total = its lines)
-- Money (append-only): 7 settlements, 15 ledger entries; charges = credits + take (I10).

\set ON_ERROR_STOP on
\ir servers.sql

-- 1. Owner O takes the Platform's 30-day listing on S1 (listing 1 -> taken by trigger)
begin;
insert into lease (lease_id, server_id, lessor_id, lessee_id, listing_id, payment_instrument_id,
                   level, lease_type, period, price_per_min) overriding system value values
    (1, :'S1', 1, 3, 1, 1, 1, 'fixed', '[2026-04-20, 2026-05-20)', 0.05);
commit;

-- 2. Handover: credentials to Owner O
begin;
insert into access_grant (grant_id, lease_id, server_id, granted_at) overriding system value values
    (1, 1, :'S1', '2026-04-20');
commit;

-- 3.
begin;
update lease set status = 'active' where lease_id = 1;
commit;

-- 4. The Platform's inference capacity on S7 goes live
begin;
update lease set status = 'active' where lease_id = 6;
commit;

-- 5. Renter S takes the spot listing on S2 (listing 2 -> taken)
begin;
insert into lease (lease_id, server_id, lessor_id, lessee_id, listing_id, payment_instrument_id,
                   level, lease_type, period, price_per_min) overriding system value values
    (3, :'S2', 1, 6, 2, 3, 1, 'spot', '[2026-04-21, 2026-04-27)', 0.04);
commit;

-- 6.
begin;
insert into access_grant (grant_id, lease_id, server_id, granted_at) overriding system value values
    (2, 3, :'S2', '2026-04-21');
commit;

-- 7.
begin;
update lease set status = 'active' where lease_id = 3;
commit;

-- 8. Inference traffic on S7 (batch table: the D2 export, not CDC, is its real path)
begin;
insert into inference_event (event_ts, server_id, customer_id, model, input_tokens, output_tokens, latency_ms) values
    ('2026-04-20 01:00', :'S7', 5, 'llm-small', 512, 128, 340),
    ('2026-04-20 13:15', :'S7', 5, 'llm-small', 2048, 256, 910),
    ('2026-04-21 09:30', :'S7', 5, 'llm-large', 1024, 512, 1820),
    ('2026-04-22 17:45', :'S7', 5, 'llm-small', 256, 64, 210),
    ('2026-04-23 22:10', :'S7', 5, 'llm-large', 4096, 1024, 3950);
commit;

-- 9. Listing 4 on S4 passes its expires_at untaken
begin;
update listing set status = 'expired' where listing_id = 4;
commit;

-- 10. Renter R takes the spot listing on S5 (listing 5 -> taken)
begin;
insert into lease (lease_id, server_id, lessor_id, lessee_id, listing_id, payment_instrument_id,
                   level, lease_type, period, price_per_min) overriding system value values
    (4, :'S5', 1, 4, 5, 2, 1, 'spot', '[2026-04-22, 2026-04-26)', 0.04);
commit;

-- 11.
begin;
insert into access_grant (grant_id, lease_id, server_id, granted_at) overriding system value values
    (3, 4, :'S5', '2026-04-22');
commit;

-- 12.
begin;
update lease set status = 'active' where lease_id = 4;
commit;

-- 13. The Platform withdraws listing 3 on S3
begin;
update listing set status = 'withdrawn' where listing_id = 3;
commit;

-- 14-16. Renter S terminates the spot lease on S2 early: shorten, revoke, end
begin;
update lease set period = '[2026-04-21, 2026-04-23)' where lease_id = 3;
commit;

begin;
update access_grant set revoked_at = '2026-04-23' where grant_id = 2;
commit;

begin;
update lease set status = 'ended', end_reason = 'lessee_terminated' where lease_id = 3;
commit;

-- 17. Unplanned maintenance on S8 (append-only events)
begin;
insert into hardware_event (event_id, server_id, event_ts, from_state, to_state, reason) overriding system value values
    (101, :'S8', '2026-04-23 08:00', 'in_service', 'maintenance', 'unplanned'),
    (102, :'S8', '2026-04-23 14:00', 'maintenance', 'in_service', 'repaired');
commit;

-- 18-20. S7's first capacity lease ends at its term; the next one starts
begin;
update lease set status = 'ended', end_reason = 'term_end' where lease_id = 6;
commit;

begin;
insert into lease (lease_id, server_id, lessor_id, lessee_id, level, lease_type, period, price_per_min) overriding system value values
    (7, :'S7', 1, 1, 1, 'spot', '[2026-04-24, 2026-04-27)', 0);
commit;

begin;
update lease set status = 'active' where lease_id = 7;
commit;

-- 21. Owner O re-lists three days of S1
begin;
insert into listing (listing_id, server_id, holder_id, holder_lease_id, offer_period, lease_type, price_per_min) overriding system value values
    (7, :'S1', 3, 1, '[2026-04-24, 2026-04-27)', 'fixed', 0.06);
commit;

-- 22. Tenant change on S1: revoke the owner, scrub (I5)
begin;
update access_grant set revoked_at = '2026-04-24' where grant_id = 1;
insert into hardware_event (event_id, server_id, event_ts, from_state, to_state, reason) overriding system value values
    (103, :'S1', '2026-04-24 00:00', 'in_service', 'scrubbing', 'tenant_change'),
    (104, :'S1', '2026-04-24 00:30', 'scrubbing', 'in_service', 'scrub_ok');
commit;

-- 23-25. Renter R takes the re-lease (listing 7 -> taken), gets credentials, goes active
begin;
insert into lease (lease_id, server_id, lessor_id, lessee_id, parent_lease_id, listing_id, payment_instrument_id,
                   level, lease_type, period, price_per_min, take_rate) overriding system value values
    (2, :'S1', 3, 4, 1, 7, 2, 2, 'fixed', '[2026-04-24 00:30, 2026-04-27)', 0.06, 0.25);
commit;

begin;
insert into access_grant (grant_id, lease_id, server_id, scrub_event_id, granted_at) overriding system value values
    (4, 2, :'S1', 104, '2026-04-24 00:30');
commit;

begin;
update lease set status = 'active' where lease_id = 2;
commit;

-- 26-29. The Platform recalls the spot lease on S5: notice, shorten, revoke, end
begin;
update lease set recall_notice_at = '2026-04-24 10:00' where lease_id = 4;
commit;

begin;
update lease set period = '[2026-04-22, 2026-04-24 12:00)' where lease_id = 4;
commit;

begin;
update access_grant set revoked_at = '2026-04-24 12:00' where grant_id = 3;
commit;

begin;
update lease set status = 'ended', end_reason = 'lessor_recalled' where lease_id = 4;
commit;

-- 30-31. Renter S takes listing 6 on S6 (-> taken), then cancels before handover
begin;
insert into lease (lease_id, server_id, lessor_id, lessee_id, listing_id, payment_instrument_id,
                   level, lease_type, period, price_per_min) overriding system value values
    (5, :'S6', 1, 6, 6, 3, 1, 'fixed', '[2026-04-25, 2026-05-02)', 0.05);
commit;

begin;
update lease set status = 'cancelled' where lease_id = 5;
commit;

-- 32. Renter R renames (party: SCD2 on type and name)
begin;
update party set name = 'Renter R Labs' where party_id = 4;
commit;

-- 33. Renter R replaces a card (reference table: current row is enough)
begin;
insert into payment_instrument (instrument_id, party_id, valid_from, valid_to) overriding system value values
    (4, 4, '2026-04-25', null);
update payment_instrument set valid_to = '2026-05-01' where instrument_id = 2;
commit;

-- 34-35. The re-lease on S1 ends at its term
begin;
update access_grant set revoked_at = '2026-04-27' where grant_id = 4;
commit;

begin;
update lease set status = 'ended', end_reason = 'term_end' where lease_id = 2;
commit;

-- 36. Owner O gets A back: scrub, new grant on lease 1 (I5)
begin;
insert into hardware_event (event_id, server_id, event_ts, from_state, to_state, reason) overriding system value values
    (105, :'S1', '2026-04-27 00:00', 'in_service', 'scrubbing', 'tenant_change'),
    (106, :'S1', '2026-04-27 00:30', 'scrubbing', 'in_service', 'scrub_ok');
insert into access_grant (grant_id, lease_id, server_id, scrub_event_id, granted_at) overriding system value values
    (5, 1, :'S1', 106, '2026-04-27 00:30');
commit;

-- 37. S7's second capacity lease ends
begin;
update lease set status = 'ended', end_reason = 'term_end' where lease_id = 7;
commit;

-- 38. Settle the week (I10 and I12 are checked at commit)
--   lease 1  10,080 min x 0.05 = 504.00          lease 2  4,290 min x 0.06 = 257.40, take 25% = 64.35
--   lease 3   2,880 min x 0.04 = 115.20, then a 60-minute refund of 2.40
--   lease 4   3,600 min x 0.04 = 144.00          inference 10.00 (all take)   supply 1,000,000 (nets to 0)
begin;
insert into settlement (settlement_id, settlement_type, kind, lease_id, customer_id, contract_id, settled_period, billable_minutes) overriding system value values
    (1, 'lease',     'charge', 1,    null, null, '[2026-04-20, 2026-04-27)',                10080),
    (2, 'lease',     'charge', 2,    null, null, '[2026-04-24 00:30, 2026-04-27)',          4290),
    (3, 'lease',     'charge', 3,    null, null, '[2026-04-21, 2026-04-23)',                2880),
    (4, 'lease',     'refund', 3,    null, null, '[2026-04-22 08:00, 2026-04-22 09:00)',    60),
    (5, 'lease',     'charge', 4,    null, null, '[2026-04-22, 2026-04-24 12:00)',          3600),
    (6, 'inference', 'charge', null, 5,    null, '[2026-04-20, 2026-04-27)',                null),
    (7, 'supply',    'charge', null, null, 1,    '[2026-01-01, 2027-01-01)',                null);
insert into ledger_entry (entry_id, settlement_id, party_id, entry_type, amount) overriding system value values
    (1,  1, 3, 'charge',          504.00), (2,  1, 1, 'lessor_credit',   504.00),
    (3,  2, 4, 'charge',          257.40), (4,  2, 3, 'lessor_credit',   193.05), (5, 2, 1, 'take', 64.35),
    (6,  3, 6, 'charge',          115.20), (7,  3, 1, 'lessor_credit',   115.20),
    (8,  4, 6, 'charge',           -2.40), (9,  4, 1, 'lessor_credit',    -2.40),
    (10, 5, 4, 'charge',          144.00), (11, 5, 1, 'lessor_credit',   144.00),
    (12, 6, 5, 'charge',           10.00), (13, 6, 1, 'take',             10.00),
    (14, 7, 2, 'supply_payment', 1000000), (15, 7, 1, 'supply_payment', -1000000);
commit;

-- 39. April invoices drafted: each customer's charge entries, total filled in next
begin;
insert into invoice (invoice_id, party_id, payment_instrument_id, billing_month, total) overriding system value values
    (1, 3, 1,    '[2026-04-01, 2026-05-01)', 0),
    (2, 4, 4,    '[2026-04-01, 2026-05-01)', 0),
    (3, 6, 3,    '[2026-04-01, 2026-05-01)', 0),
    (4, 5, null, '[2026-04-01, 2026-05-01)', 0);
insert into invoice_line (invoice_id, entry_id) values
    (1, 1), (2, 3), (2, 10), (3, 6), (3, 8), (4, 12);
commit;

-- 40. Invoices finalized: total = sum of its lines (B2)
begin;
update invoice i set total = s.total
from (select l.invoice_id, sum(e.amount) as total
      from invoice_line l join ledger_entry e using (entry_id) group by l.invoice_id) s
where i.invoice_id = s.invoice_id;
commit;
-- Explicit ids here stay below 1000, where base.sql started the identity sequences.
