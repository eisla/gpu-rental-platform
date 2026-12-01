-- Partitioning evidence (design.md, archive decisions 1-3): the same two queries on the partitioned
-- inference_event and on inference_event_flat, an unpartitioned copy with the same rows and the same
-- primary key (event_ts, event_id), loaded in key order and analyzed. A fair baseline: both have a
-- time-leading index, so the flat table is not a full-scan strawman.
-- Run on gpu_m5_week (local, scale 1); scripts/m6_local.sh writes the output to outputs/m6/plans.txt.
-- Drops inference_event_flat at the end:
--   psql -v ON_ERROR_STOP=1 -d gpu_m5_week -f sql/evidence/partitioning.sql
-- Warm cache: one unmeasured run, then five measured; the summary is the median. JIT is off for both
-- (at this size it adds compile time unrelated to the table layout). Parallel workers stay at default.

\set ON_ERROR_STOP on
set client_min_messages = warning;
set time zone 'UTC';
set jit = off;

\echo == Environment
select version();
select name, setting from pg_settings where name in ('shared_buffers', 'jit', 'max_parallel_workers_per_gather') order by 1;

\echo == Build inference_event_flat
drop table if exists inference_event_flat;
create table inference_event_flat (like inference_event including all);
insert into inference_event_flat overriding system value
select * from inference_event order by event_ts, event_id;
vacuum analyze inference_event_flat;
analyze inference_event;

select 'inference_event' as tbl, (select count(*) from inference_event) as rows,
       pg_size_pretty((select sum(pg_total_relation_size(inhrelid)) from pg_inherits
                       where inhparent = 'inference_event'::regclass)) as size
union all
select 'inference_event_flat', (select count(*) from inference_event_flat),
       pg_size_pretty(pg_total_relation_size('inference_event_flat'));

-- The customer with the most events on Wednesday 04-22: the one-day sum's busiest case.
select customer_id as cust from inference_event
where event_ts >= '2026-04-22' and event_ts < '2026-04-23'
group by 1 order by count(*) desc limit 1 \gset

-- Q1 is settle_inference()'s query for one customer and day; Q2 a two-hour time range across customers.
\set q1_part 'select round(sum(e.input_tokens * pr.input_per_mtok + e.output_tokens * pr.output_per_mtok) / 1000000, 4) from inference_event e join inference_price pr using (model) where e.customer_id = ' :cust ' and e.event_ts >= ''2026-04-22'' and e.event_ts < ''2026-04-23'''
\set q1_flat 'select round(sum(e.input_tokens * pr.input_per_mtok + e.output_tokens * pr.output_per_mtok) / 1000000, 4) from inference_event_flat e join inference_price pr using (model) where e.customer_id = ' :cust ' and e.event_ts >= ''2026-04-22'' and e.event_ts < ''2026-04-23'''
\set q2_part 'select count(*), sum(input_tokens), sum(output_tokens) from inference_event where event_ts >= ''2026-04-22 10:00'' and event_ts < ''2026-04-22 12:00'''
\set q2_flat 'select count(*), sum(input_tokens), sum(output_tokens) from inference_event_flat where event_ts >= ''2026-04-22 10:00'' and event_ts < ''2026-04-22 12:00'''

create temp table bench (query text, tbl text, run int, ms numeric, shared_hit bigint, shared_read bigint);

-- One warm-up, then five measured runs of EXPLAIN (ANALYZE, BUFFERS); the top node's buffers include its children.
create function pg_temp.bench(query text, tbl text, q text) returns void language plpgsql as $$
declare
    plan json;
begin
    execute 'explain (analyze, buffers, format json) ' || q into plan;
    for i in 1..5 loop
        execute 'explain (analyze, buffers, format json) ' || q into plan;
        insert into bench values (query, tbl, i, (plan -> 0 ->> 'Execution Time')::numeric,
            (plan -> 0 -> 'Plan' ->> 'Shared Hit Blocks')::bigint, (plan -> 0 -> 'Plan' ->> 'Shared Read Blocks')::bigint);
    end loop;
end $$;

\o /dev/null
select pg_temp.bench('Q1 one customer, one day', 'partitioned', :'q1_part');
select pg_temp.bench('Q1 one customer, one day', 'flat',        :'q1_flat');
select pg_temp.bench('Q2 two hours, all customers', 'partitioned', :'q2_part');
select pg_temp.bench('Q2 two hours, all customers', 'flat',        :'q2_flat');
\o

\echo
\echo == Summary: median of 5 warm runs (local Docker pg17, scale 1, 3M events; shared_buffers 128MB)
select query, tbl as "table",
       round(percentile_cont(0.5) within group (order by ms)::numeric, 2) as median_ms,
       round(min(ms), 2) as min_ms, round(max(ms), 2) as max_ms,
       percentile_cont(0.5) within group (order by shared_hit + shared_read)::bigint as median_buffers
from bench group by 1, 2 order by 1, 2 desc;

\echo
\echo == Plans (one warm run each, costs off)
\echo -- Q1 partitioned
explain (analyze, buffers, costs off, summary off) :q1_part;
\echo -- Q1 flat
explain (analyze, buffers, costs off, summary off) :q1_flat;
\echo -- Q2 partitioned
explain (analyze, buffers, costs off, summary off) :q2_part;
\echo -- Q2 flat
explain (analyze, buffers, costs off, summary off) :q2_flat;

\echo
\echo == Pages: the day's partition, its index and the flat table's index
select relname, relpages from pg_class
where relname in ('inference_event_20260422', 'inference_event_20260422_pkey', 'inference_event_flat_pkey') order by 1;

drop table inference_event_flat;   -- evidence only, like retention.sql's copies
