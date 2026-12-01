-- Retention evidence (design.md, archive decision 3): removing one day, 04-21, from a flat table (DELETE, then
-- the VACUUM it needs) against a partitioned one (DETACH + DROP of the day's partition). Measures clock
-- time, WAL bytes, table size and dead tuples. Runs on throwaway copies, ret_flat and ret_part (with a
-- default partition, as in the schema), and drops them at the end; gpu_m5_week's tables are untouched.
-- Each measured statement runs on its own (autocommit) after a CHECKPOINT, so each pays the same
-- first-touch full-page writes. One run; WAL, sizes and dead tuples repeat exactly, times by a few ms.
-- scripts/m6_local.sh writes the output to outputs/m6/retention.txt:
--   psql -v ON_ERROR_STOP=1 -d gpu_m5_week -f sql/evidence/retention.sql

\set ON_ERROR_STOP on
set client_min_messages = warning;
set time zone 'UTC';

\echo == Build the copies
drop table if exists ret_flat, ret_part;
create table ret_flat (like inference_event including all);
insert into ret_flat overriding system value select * from inference_event order by event_ts, event_id;

create table ret_part (like inference_event including all) partition by range (event_ts);
select format('create table ret_part_%s partition of ret_part for values from (%L) to (%L)',
              to_char(d, 'YYYYMMDD'), d, d + interval '1 day')
from generate_series(timestamptz '2026-04-20', '2026-04-26', interval '1 day') d \gexec
create table ret_part_default partition of ret_part default;
insert into ret_part overriding system value select * from inference_event order by event_ts, event_id;
vacuum analyze ret_flat;
vacuum analyze ret_part;

create temp table ret (n serial, step text, rows bigint, ms numeric, wal_bytes numeric, size_after bigint, dead_after bigint);

create function pg_temp.part_size() returns bigint language sql as $$
    select coalesce(sum(pg_total_relation_size(inhrelid)), 0)::bigint from pg_inherits where inhparent = 'ret_part'::regclass
$$;

select pg_total_relation_size('ret_flat') as flat_before, pg_temp.part_size() as part_before,
       (select count(*) from ret_flat where event_ts >= '2026-04-21' and event_ts < '2026-04-22') as day_rows \gset

-- Flat: DELETE the day --------------------------------------------------------------------------
checkpoint;
select clock_timestamp() as t0, pg_current_wal_insert_lsn() as l0 \gset
delete from ret_flat where event_ts >= '2026-04-21' and event_ts < '2026-04-22';
select clock_timestamp() as t1, pg_current_wal_insert_lsn() as l1 \gset
select pg_stat_force_next_flush();
insert into ret (step, rows, ms, wal_bytes, size_after, dead_after)
select 'flat: DELETE one day', :day_rows, extract(epoch from :'t1'::timestamptz - :'t0'::timestamptz) * 1000,
       pg_wal_lsn_diff(:'l1', :'l0'), pg_total_relation_size('ret_flat'),
       (select n_dead_tup from pg_stat_user_tables where relname = 'ret_flat');

-- Flat: the VACUUM the DELETE leaves behind -------------------------------------------------------
checkpoint;
select clock_timestamp() as t0, pg_current_wal_insert_lsn() as l0 \gset
vacuum ret_flat;
select clock_timestamp() as t1, pg_current_wal_insert_lsn() as l1 \gset
select pg_stat_force_next_flush();
insert into ret (step, rows, ms, wal_bytes, size_after, dead_after)
select 'flat: VACUUM after it', null, extract(epoch from :'t1'::timestamptz - :'t0'::timestamptz) * 1000,
       pg_wal_lsn_diff(:'l1', :'l0'), pg_total_relation_size('ret_flat'),
       (select n_dead_tup from pg_stat_user_tables where relname = 'ret_flat');

-- Partitioned: DETACH + DROP --------------------------------------------------------------------
checkpoint;
select clock_timestamp() as t0, pg_current_wal_insert_lsn() as l0 \gset
alter table ret_part detach partition ret_part_20260421;
drop table ret_part_20260421;
select clock_timestamp() as t1, pg_current_wal_insert_lsn() as l1 \gset
insert into ret (step, rows, ms, wal_bytes, size_after, dead_after)
select 'partitioned: DETACH + DROP', :day_rows, extract(epoch from :'t1'::timestamptz - :'t0'::timestamptz) * 1000,
       pg_wal_lsn_diff(:'l1', :'l0'), pg_temp.part_size(), 0;

\echo
\echo == Removing 04-21 (local Docker pg17, scale 1, 3M events; CHECKPOINT before each step)
select step, rows, round(ms, 1) as ms, pg_size_pretty(wal_bytes) as wal, wal_bytes,
       pg_size_pretty(size_after) as size_after, dead_after
from ret order by n;
select pg_size_pretty(:flat_before::bigint) as flat_before, pg_size_pretty(:part_before::bigint) as partitioned_before;

-- Decision 9: CONCURRENTLY is refused while a default partition exists. The one expected error in this file.
\echo
\echo == DETACH ... CONCURRENTLY with a default partition (expected to fail)
\set ON_ERROR_STOP off
alter table ret_part detach partition ret_part_20260422 concurrently;
\set ON_ERROR_STOP on

drop table ret_flat, ret_part;
