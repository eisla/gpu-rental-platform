-- Tests for create_inference_partitions(): one partition per UTC day, safe to rerun,
-- events land in their day's partition, and a query on one day reads only that partition.
-- Runs in one transaction and rolls back:
--   psql -v ON_ERROR_STOP=1 -d <db> -f sql/tests/partitions.sql

\set ON_ERROR_STOP on
set client_min_messages = warning;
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

-- The tables a query's plan reads, from EXPLAIN (FORMAT JSON).
create function pg_temp.plan_relations(q text) returns text language plpgsql as $$
declare
    plan json;
begin
    execute 'explain (format json) ' || q into plan;
    return (select string_agg(distinct m[1], ',') from regexp_matches(plan::text, '"Relation Name": "([^"]+)"', 'g') m);
end $$;

insert into party (party_id, party_type, name) overriding system value values (1, 'platform', 'the Platform'),
    (2, 'supplier', 'Supplier A'), (5, 'customer', 'Inference customer I');
insert into supply_contract (contract_id, supplier_id, term, upfront_amount) overriding system value values
    (1, 2, '[2026-01-01, 2027-01-01)', 1000000);
insert into server (server_id, contract_id, cluster_id, gpu_spec, gpu_count) values ('s2', 1, 'c1', 'A100', 8);
insert into inference_price (model, input_per_mtok, output_per_mtok) values ('genai', 0.50, 1.50);

select pg_temp.check('the week gets 7 daily partitions',
    $$select create_inference_partitions('2026-04-20', '2026-04-27')$$, '7');
select pg_temp.check('rerunning creates none',
    $$select create_inference_partitions('2026-04-20', '2026-04-27')$$, '0');
select pg_temp.check('partitions are named by UTC day',
    $$select string_agg(c.relname, ',' order by c.relname) from pg_inherits i join pg_class c on c.oid = i.inhrelid
      where i.inhparent = 'inference_event'::regclass and c.relname <> 'inference_event_default'$$,
    'inference_event_20260420,inference_event_20260421,inference_event_20260422,inference_event_20260423,'
    'inference_event_20260424,inference_event_20260425,inference_event_20260426');

insert into inference_event (event_ts, server_id, customer_id, model, input_tokens, output_tokens, latency_ms) values
    ('2026-04-21 00:00', 's2', 5, 'genai', 1, 1, 1),    -- first instant of Tuesday
    ('2026-04-21 23:59:59.999', 's2', 5, 'genai', 1, 1, 1),
    ('2026-04-27 00:00', 's2', 5, 'genai', 1, 1, 1);    -- after the week: the default partition

select pg_temp.check('an event lands in its UTC day''s partition, both edges',
    $$select string_agg(distinct tableoid::regclass::text, ',') from inference_event
      where event_ts >= '2026-04-21' and event_ts < '2026-04-22'$$, 'inference_event_20260421');
select pg_temp.check('an event outside the partitioned days lands in the default',
    $$select tableoid::regclass::text from inference_event where event_ts = '2026-04-27 00:00'$$, 'inference_event_default');
select pg_temp.check('a one-day query reads only that day''s partition (pruning)',
    $$select pg_temp.plan_relations('select count(*) from inference_event where event_ts >= ''2026-04-21'' and event_ts < ''2026-04-22''')$$,
    'inference_event_20260421');

select label, case when ok then 'PASS' else 'FAIL' end as result, left(detail, 110) as detail
from result order by n;
select count(*) filter (where ok) as passed, count(*) filter (where not ok) as failed from result;

rollback;
