-- Server selection: 10 A100 servers for the re-leasing prototype backdrop, days 109-115.
-- Decisions and result: docs/releasing-prototype/design.md, "Server selection". Run from the repo root:
--   uv run duckdb-cli cluster-trace-gpu-v2026/lakehouse.duckdb -c ".read sql/select_servers.sql"
-- Prints the 10 servers and writes their hourly extract to cluster-trace-gpu-v2026/outputs/select_servers.csv.
--
-- Rule (fixed, so a rerun gives the same 10):
--   1. Pool: A100, 8 GPUs, present all 168 hours, one cluster (525 servers).
--   2. Hourly occupancy = least(sum(used_gpu_hours), gpu_count) / gpu_count; hours with no pods = 0.
--   3. Label: idle < 0.1, busy > 0.9, else mid.
--   4. Group, first match wins: shift, mostly busy, mostly idle, mixed, other.
--   5. Pick by fewest label switches, ties by server_id: 1 shift, 3 mostly busy, 2 mostly idle, 4 mixed.

create or replace temp table occupancy_hour as (
    with active_servers as (
        select
            server_id, gpu_count, count(distinct day*24 + hour) as hours_active
        from server_hourly
        where true
            and gpu_spec_public = 'A100'
            and gpu_count = 8
            and day between 109 and 115
        group by all
        having
            count(*) = 24*7
            and count(distinct cluster_id) = 1
    ),

    pods as (
        select server_id, day, hour, used_gpu_hours
        from pod_hourly
        where true
            and day between 109 and 115
            and gpu_request > 0
    ),

    occupancy_hour as (
        select
            a.server_id,
            s.day,
            s.hour,
            s.day*24 + s.hour as day_hr,
            round(coalesce(sum(p.used_gpu_hours), 0), 6) as used_gpu_hours,
            max(a.gpu_count) as capacity_gpu_hours,
            -- use least() to cap occupancy at 1.0 (DQ2); ~6% of server hours are overcap
            -- round because DuckDB sums in parallel, which changes float totals (7.9999999 vs 8.0);
            -- 6 decimals removes that noise without throwing away signal
            least(round(coalesce(sum(p.used_gpu_hours), 0), 6), max(a.gpu_count)) / max(a.gpu_count) as occupancy
        from
            active_servers a
            join server_hourly s on ( a.server_id = s.server_id and s.day between 109 and 115 )
            left join pods p on ( s.server_id = p.server_id and s.day = p.day and s.hour = p.hour )
        where true
        group by all
    )

    select
        server_id,
        day, hour, day_hr,
        used_gpu_hours, capacity_gpu_hours, occupancy,
        case
            when occupancy < 0.1 then 'idle'
            when occupancy > 0.9 then 'busy'
            else 'mid'
        end as label
    from
        occupancy_hour
);

create or replace temp table occupancy_week as (
    select
        server_id,
        case
            -- busy the first three days, idle the last three
            when count_if(day between 109 and 111 and label = 'busy') / (3.0 * 24) >= 0.8
                and count_if(day between 113 and 115 and label = 'idle') / (3.0 * 24) >= 0.6
                then 'shift'
            when count_if(label = 'busy') / (7.0 * 24) >= 0.8 then 'mostly busy'
            when count_if(label = 'idle') / (7.0 * 24) >= 0.8 then 'mostly idle'
            when count_if(label = 'idle') / (7.0 * 24) >= 0.2 then 'mixed'
            else 'other'
        end as occupancy_group,
        count(*) as total,                        -- should be 168
        count_if(label = 'busy') as busy_cnt,
        count_if(label = 'idle') as idle_cnt
    from
        occupancy_hour
    group by all
);

create or replace temp table servers_ranked as (
    with state_changes as (
        select *, lag(label, 1) over (partition by server_id order by day_hr asc) as prev_label
        from occupancy_hour
    ),

    total_state_changes as (
        select server_id, count_if(label != prev_label) as switches
        from state_changes
        group by all
    )

    select
        ow.*,
        s.switches,
        row_number() over (partition by ow.occupancy_group order by s.switches asc, ow.server_id asc) as switch_rank
    from
        occupancy_week ow
        join total_state_changes s using (server_id)
);

create or replace temp table prototype_servers as (
select
    server_id, occupancy_group, switches,
    100 * round(busy_cnt / (7.0 * 24), 3) as busy_share,
    100 * round(idle_cnt / (7.0 * 24), 3) as idle_share
from servers_ranked
where
    (occupancy_group = 'shift' and switch_rank <= 1)
    or (occupancy_group = 'mostly busy' and switch_rank <= 3)
    or (occupancy_group = 'mostly idle' and switch_rank <= 2)
    or (occupancy_group = 'mixed' and switch_rank <= 4)
);

select * from prototype_servers order by occupancy_group, switches, server_id;

-- The extract the prototype loads (usage_hour) and the deck draws: 10 servers × 168 hours, 1,680 rows,
-- 17 over capacity (design.md, "Data quality").
copy (
    select oh.*, oh.used_gpu_hours > oh.capacity_gpu_hours as over_cap
    from occupancy_hour oh
    join prototype_servers using (server_id)
    order by server_id, day_hr
) to 'cluster-trace-gpu-v2026/outputs/select_servers.csv' (header);
