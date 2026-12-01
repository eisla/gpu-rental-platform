-- Tests for archive_inference_day(): it drops a day's partition only when the export's
-- totals match, every customer with a non-zero charge that day is settled for it (a charge that rounds
-- to 0 posts nothing, so it is exempt), and the default partition is empty; each refusal changes
-- nothing. A success leaves a manifest row, which is append-only.
-- Runs in one transaction and rolls back:
--   psql -v ON_ERROR_STOP=1 -d <db> -f sql/tests/archive.sql

\set ON_ERROR_STOP on
set client_min_messages = warning;
set time zone 'UTC';
begin;

create temp table result (n serial, label text, ok boolean, detail text);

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

-- Pass if stmt fails with an error containing fragment; the subtransaction rolls back either way.
create function pg_temp.expect_error(label text, stmt text, fragment text) returns void language plpgsql as $$
begin
    begin
        execute stmt;
        raise exception 'test-no-error';
    exception when others then
        insert into result (label, ok, detail) values (label,
            sqlerrm <> 'test-no-error' and position(fragment in sqlerrm) > 0,
            case when sqlerrm = 'test-no-error' then 'statement succeeded' else sqlerrm end);
    end;
end $$;

insert into party (party_id, party_type, name) overriding system value values (1, 'platform', 'the Platform'),
    (2, 'supplier', 'Supplier A'), (5, 'customer', 'Inference customer I'), (6, 'customer', 'Inference customer J'),
    (7, 'customer', 'Inference customer K');
insert into supply_contract (contract_id, supplier_id, term, upfront_amount) overriding system value values
    (1, 2, '[2026-01-01, 2027-01-01)', 1000000);
insert into server (server_id, contract_id, cluster_id, gpu_spec, gpu_count) values ('s2', 1, 'c1', 'A100', 8);
insert into inference_price (model, input_per_mtok, output_per_mtok) values ('genai', 0.50, 1.50);
select create_inference_partitions('2026-04-20', '2026-04-27');

-- Tuesday 04-21: 4 events, 6001 input and 3500 output tokens, both edges of the UTC day. Customer 7's
-- charge rounds to 0, so settle_inference() posts nothing and the day must archive anyway.
-- Wednesday 04-22: 1 event at its first instant, which a <= upper bound would wrongly count.
insert into inference_event (event_ts, server_id, customer_id, model, input_tokens, output_tokens, latency_ms) values
    ('2026-04-21 00:00:00',        's2', 5, 'genai', 1000, 1000, 10),
    ('2026-04-21 23:59:59.999999', 's2', 5, 'genai', 3000,  500, 10),
    ('2026-04-21 12:00',           's2', 6, 'genai', 2000, 2000, 10),
    ('2026-04-21 12:00',           's2', 7, 'genai',    1,    0, 10),   -- 0.0000005, rounds to 0
    ('2026-04-22 00:00:00',        's2', 5, 'genai', 2000, 2000, 10);

\set key '''archive/inference_event/day=2026-04-21/part-0.parquet'''

-- Refusals ---------------------------------------------------------------------------------

select settle_inference(5, '[2026-04-21, 2026-04-22)');
select pg_temp.expect_error('refuses while one customer with a charge that day is unsettled',
    format('select archive_inference_day(%L, 4, 6001, 3500, %L)', '2026-04-21', :key), 'customer 6 has');

select settle_inference(6, '[2026-04-21, 2026-04-22)');

select pg_temp.expect_error('refuses a row count that differs from the partition',
    format('select archive_inference_day(%L, 5, 6001, 3500, %L)', '2026-04-21', :key), 'totals');
select pg_temp.expect_error('refuses input tokens that differ',
    format('select archive_inference_day(%L, 4, 6002, 3500, %L)', '2026-04-21', :key), 'totals');
select pg_temp.expect_error('refuses output tokens that differ',
    format('select archive_inference_day(%L, 4, 6001, 3499, %L)', '2026-04-21', :key), 'totals');
select pg_temp.expect_error('refuses a day with no partition',
    format('select archive_inference_day(%L, 0, 0, 0, %L)', '2026-05-01', :key), 'no partition');

insert into inference_event (event_ts, server_id, customer_id, model, input_tokens, output_tokens, latency_ms) values
    ('2026-04-27 00:00', 's2', 5, 'genai', 1, 1, 1);    -- a stray: no partition for 04-27
select pg_temp.expect_error('refuses while the default partition has rows',
    format('select archive_inference_day(%L, 4, 6001, 3500, %L)', '2026-04-21', :key), 'default partition');
delete from inference_event_default;

select pg_temp.check('after the refusals the partition is still attached',
    $$select count(*) from pg_inherits where inhrelid = 'inference_event_20260421'::regclass
      and inhparent = 'inference_event'::regclass$$, '1');
select pg_temp.check('after the refusals the manifest is empty', 'select count(*) from inference_archive', '0');

-- Success ----------------------------------------------------------------------------------
-- The archive job's psql may run in the laptop's zone; the day must still mean the UTC day.

set time zone 'America/Los_Angeles';
select pg_temp.check('in any session zone, with matching totals it archives the UTC day and returns its row count',
    format('select archive_inference_day(%L, 4, 6001, 3500, %L)', '2026-04-21', :key), '4');
set time zone 'UTC';
select pg_temp.check('the partition is gone',
    $$select to_regclass('inference_event_20260421') is null$$, 'true');
select pg_temp.check('the manifest row records the day, totals and key',
    $$select concat_ws(',', day, row_count, input_tokens, output_tokens, s3_key) from inference_archive$$,
    '2026-04-21,4,6001,3500,archive/inference_event/day=2026-04-21/part-0.parquet');
select pg_temp.check('other days are still queryable, including the first instant of 04-22',
    $$select count(*) from inference_event where event_ts >= '2026-04-22' and event_ts < '2026-04-23'$$, '1');
select pg_temp.check('nothing from the archived day is left anywhere',
    $$select count(*) from inference_event where event_ts >= '2026-04-21' and event_ts < '2026-04-22'$$, '0');

select pg_temp.expect_error('refuses a second run for the same day',
    format('select archive_inference_day(%L, 4, 6001, 3500, %L)', '2026-04-21', :key), 'already archived');
select pg_temp.expect_error('the manifest cannot be updated',
    $$update inference_archive set row_count = 0$$, 'append-only');
select pg_temp.expect_error('the manifest cannot be deleted from',
    $$delete from inference_archive$$, 'append-only');

select label, case when ok then 'PASS' else 'FAIL' end as result, left(detail, 110) as detail
from result order by n;
select count(*) filter (where ok) as passed, count(*) filter (where not ok) as failed from result;

rollback;
