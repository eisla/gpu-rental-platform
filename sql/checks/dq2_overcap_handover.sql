-- DQ2 (capacity) follow-up, run on days 109-115. Result recorded in
-- docs/releasing-prototype/design.md, "Data quality". Run against the views in sql/views.sql.
-- Hand-over test: is the excess usage in over-capacity server-hours explained by pods
-- whose first or last hour is that hour (one pod ends and another starts in the same hour)?
-- Window: days 109-115. Spans read one day either side, so pods still running at the
-- window edges are not counted as starting or ending there.
with pod_span as (
    select
        pod_id,
        min(day * 24 + hour) as first_hr,
        max(day * 24 + hour) as last_hr
    from pod_hourly
    where day between 108 and 116
      and gpu_request > 0
    group by pod_id
),

pod_use as (
    select
        p.server_id,
        p.day,
        p.hour,
        p.day * 24 + p.hour as day_hr,
        p.pod_id,
        p.used_gpu_hours
    from pod_hourly p
    where p.day between 109 and 115
      and p.gpu_request > 0
),

server_hour as (
    select
        u.server_id,
        u.day,
        u.hour,
        any_value(s.gpu_count) as gpu_count,
        sum(u.used_gpu_hours) as used,
        sum(u.used_gpu_hours) filter (
            where u.day_hr = sp.first_hr or u.day_hr = sp.last_hr
        ) as boundary_used,
        count(*) as pods,
        count(*) filter (
            where u.day_hr = sp.first_hr or u.day_hr = sp.last_hr
        ) as boundary_pods
    from pod_use u
    join pod_span sp using (pod_id)
    join server_hourly s using (server_id, day, hour)
    group by u.server_id, u.day, u.hour
),

over_cap as (
    select
        *,
        used - gpu_count as excess,
        coalesce(boundary_used, 0) >= used - gpu_count - 1e-9 as covered
    from server_hour
    where used > gpu_count + 1e-9
)

select
    count(*) as over_cap_hours,
    round(sum(excess)) as total_excess,
    round(sum(boundary_used)) as total_boundary_used,
    count_if(covered) as hours_covered,
    round(count_if(covered) / count(*), 3) as share_covered,
    count_if(boundary_pods = 0) as hours_no_boundary_pod
from over_cap;

-- To keep the per-hour detail instead, replace the final select with:
-- copy (select * from over_cap order by server_id, day, hour)
--   to 'cluster-trace-gpu-v2026/outputs/handover_test.csv' (header);
