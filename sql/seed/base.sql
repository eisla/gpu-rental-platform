-- Seed, part 1: the state before the DMS task starts. DMS's full load copies it as Op = I.
-- Run from the repo root, after sql/schema.sql, on an empty database:
--   psql -v ON_ERROR_STOP=1 -d gpu_rental -f sql/seed/base.sql
-- Then start the DMS task, wait for CDC, and run sql/seed/scenario.sql: every change made there
-- reaches the lake with its own commit time, which is what the SCD2 models are built from.
--
-- Times: trace day 0 = 2026-01-01, so the selected week (days 109-115) is Mon 2026-04-20 to Mon 2026-04-27.
-- Servers are the 10 from sql/select_servers.sql; usage_hour is that query's output.

\set ON_ERROR_STOP on

-- Server roles S1-S10, shared with scenario.sql:
--   S1 owner lease + re-lease  S2 spot, lessee terminates   S3 listing withdrawn   S4 listing expires
--   S5 spot, lessor recalls     S6 lease cancelled           S7 Platform inference  S8 maintenance
--   S9, S10 unleased
\ir servers.sql

begin;

-- Parties: the Platform, one supplier, four customers
insert into party (party_id, party_type, name) overriding system value values
    (1, 'platform', 'the Platform'),
    (2, 'supplier', 'Supplier A'),
    (3, 'customer', 'Owner O'),
    (4, 'customer', 'Renter R'),
    (5, 'customer', 'Inference customer I'),
    (6, 'customer', 'Renter S');

insert into payment_instrument (instrument_id, party_id, valid_from, valid_to) overriding system value values
    (1, 3, '2026-01-01', null),
    (2, 4, '2026-01-01', null),
    (3, 6, '2026-01-01', null);

-- One contract for all 10 servers; B3 spreads the upfront amount over them
insert into supply_contract (contract_id, supplier_id, term, upfront_amount) overriding system value values
    (1, 2, '[2026-01-01, 2027-01-01)', 1000000);

insert into server (server_id, contract_id, cluster_id, gpu_spec, gpu_count, available_from) values
    (:'S1', 1, '2f9611355f71fe804da2606899ddfb36', 'A100', 8, '2026-04-02'),
    (:'S2', 1, '2f9611355f71fe804da2606899ddfb36', 'A100', 8, '2026-04-02'),
    (:'S3', 1, '2f9611355f71fe804da2606899ddfb36', 'A100', 8, '2026-04-02'),
    (:'S4', 1, '2f9611355f71fe804da2606899ddfb36', 'A100', 8, '2026-04-02'),
    (:'S5', 1, '3330332f7c89a45601e76985c7538c6d', 'A100', 8, '2026-04-02'),
    (:'S6', 1, '2f9611355f71fe804da2606899ddfb36', 'A100', 8, '2026-04-02'),
    (:'S7', 1, '2f9611355f71fe804da2606899ddfb36', 'A100', 8, '2026-04-02'),
    (:'S8', 1, '2f9611355f71fe804da2606899ddfb36', 'A100', 8, '2026-04-02'),
    (:'S9', 1, '2f9611355f71fe804da2606899ddfb36', 'A100', 8, '2026-04-02'),
    (:'S10', 1, '2f9611355f71fe804da2606899ddfb36', 'A100', 8, '2026-04-02');

-- Every server delivered and brought up before the week starts
insert into hardware_event (server_id, event_ts, from_state, to_state, reason)
select s, '2026-04-01', 'none', 'initializing', 'delivered'
from unnest(array[:'S1', :'S2', :'S3', :'S4', :'S5', :'S6', :'S7', :'S8', :'S9', :'S10']) s;
insert into hardware_event (server_id, event_ts, from_state, to_state, reason)
select s, '2026-04-02', 'initializing', 'in_service', 'bring_up_ok'
from unnest(array[:'S1', :'S2', :'S3', :'S4', :'S5', :'S6', :'S7', :'S8', :'S9', :'S10']) s;

-- Open listings by the Platform; scenario.sql takes, withdraws or expires each one
insert into listing (listing_id, server_id, holder_id, offer_period, lease_type, price_per_min, expires_at) overriding system value values
    (1, :'S1', 1, '[2026-04-20, 2026-05-20)', 'fixed', 0.05, null),          -- taken by Owner O (lease 1)
    (2, :'S2', 1, '[2026-04-20, 2026-04-27)', 'spot',  0.04, null),          -- taken by Renter S (lease 3)
    (3, :'S3', 1, '[2026-04-20, 2026-05-20)', 'fixed', 0.05, null),          -- withdrawn
    (4, :'S4', 1, '[2026-04-20, 2026-05-20)', 'fixed', 0.05, '2026-04-22'),  -- expires
    (5, :'S5', 1, '[2026-04-22, 2026-04-27)', 'spot',  0.04, null),          -- taken by Renter R (lease 4)
    (6, :'S6', 1, '[2026-04-25, 2026-05-02)', 'fixed', 0.05, null);          -- taken by Renter S, then cancelled (lease 5)

-- The Platform's own capacity lease on S7 for inference (no listing: lessor = lessee)
insert into lease (lease_id, server_id, lessor_id, lessee_id, level, lease_type, period, price_per_min) overriding system value values
    (6, :'S7', 1, 1, 1, 'spot', '[2026-04-20, 2026-04-24)', 0);

commit;

-- The trace extract: 10 servers x 168 hours
\copy usage_hour from 'cluster-trace-gpu-v2026/outputs/select_servers.csv' with (format csv, header true)

-- Explicit ids above; move each identity sequence past them (scenario.sql also uses explicit ids)
select setval(pg_get_serial_sequence(table_name, column_name), 1000, false)
from information_schema.columns
where table_schema = 'public' and is_identity = 'YES';
