-- The book: minutes in each state for every server-hour of its supply contract term (B1).
-- Each minute has one state, by precedence: hardware first (scrubbing; out of service = any other
-- state but in service, including initializing and not yet delivered); then a re-lease; then a
-- primary lease; else unleased. A lease counts over its period unless cancelled, as I1 in Postgres.
-- Billable minutes are lease minutes minus out-of-service minutes, so a scrub inside a lease is
-- billable to its holder (domain-language.md) while a scrub outside any lease is the Platform's cost.
-- Each hour is cut at every hardware event and lease boundary inside it, so minutes are exact.
with servers as (
    select
        server_id,
        cast(term_start as timestamp) as term_start,
        cast(term_end as timestamp) as term_end
    from {{ ref('dim_server') }}
),

hardware as (
    select
        server_id,
        to_state as state,
        cast(event_ts as timestamp) as state_start,
        lead(cast(event_ts as timestamp)) over (partition by server_id order by event_ts) as state_end
    from {{ latest_version(ref('stg_hardware_event'), 'event_id') }} as he
),

leases as (
    select
        server_id,
        level,
        cast(period_start as timestamp) as period_start,
        cast(period_end as timestamp) as period_end
    from {{ ref('dim_lease') }}
    where is_current and status <> 'cancelled'
),

cuts as (
    select s.server_id, h.hour_start as cut
    from servers s
    join {{ ref('dim_hour') }} h on h.hour_start >= s.term_start and h.hour_start < s.term_end
    union
    select server_id, state_start from hardware
    union
    select server_id, period_start from leases
    union
    select server_id, period_end from leases
),

segments as (
    select
        c.server_id,
        c.cut as segment_start,
        coalesce(lead(c.cut) over (partition by c.server_id order by c.cut), s.term_end) as segment_end
    from cuts c
    join servers s on s.server_id = c.server_id
    where c.cut >= s.term_start and c.cut < s.term_end
),

top_lease as (
    select g.server_id, g.segment_start, max(l.level) as level
    from segments g
    join leases l
        on l.server_id = g.server_id
        and g.segment_start >= l.period_start
        and g.segment_start < l.period_end
    group by 1, 2
),

classified as (
    select
        g.server_id,
        date_trunc('hour', g.segment_start) as hour_start,
        datediff(second, g.segment_start, g.segment_end) / 60.0 as minutes,
        case
            when hw.state = 'scrubbing' then 'scrubbing'
            when coalesce(hw.state, 'none') <> 'in_service' then 'out_of_service'
            when tl.level = 2 then 're_lease'
            when tl.level = 1 then 'primary'
            else 'unleased'
        end as state,
        tl.level is not null and hw.state in ('in_service', 'scrubbing') as is_billable
    from segments g
    left join hardware hw
        on hw.server_id = g.server_id
        and g.segment_start >= hw.state_start
        and (hw.state_end is null or g.segment_start < hw.state_end)
    left join top_lease tl
        on tl.server_id = g.server_id and tl.segment_start = g.segment_start
),

book as (
    select
        server_id,
        hour_start,
        cast(sum(case when state = 'primary' then minutes else 0 end) as numeric(6, 2)) as primary_minutes,
        cast(sum(case when state = 're_lease' then minutes else 0 end) as numeric(6, 2)) as re_lease_minutes,
        cast(sum(case when state = 'scrubbing' then minutes else 0 end) as numeric(6, 2)) as scrubbing_minutes,
        cast(sum(case when state = 'out_of_service' then minutes else 0 end) as numeric(6, 2)) as out_of_service_minutes,
        cast(sum(case when state = 'unleased' then minutes else 0 end) as numeric(6, 2)) as unleased_minutes,
        cast(sum(case when is_billable then minutes else 0 end) as numeric(6, 2)) as billable_minutes
    from classified
    group by 1, 2
),

usage as (
    select
        server_id,
        dateadd(hour, day_hr, cast('{{ var("trace_day0") }}' as timestamp)) as hour_start,
        used_gpu_hours,
        capacity_gpu_hours,
        occupancy,
        label
    from {{ latest_version(ref('stg_usage_hour'), 'server_id, day_hr') }} as uh
)

select
    b.server_id,
    b.hour_start,
    b.primary_minutes,
    b.re_lease_minutes,
    b.scrubbing_minutes,
    b.out_of_service_minutes,
    b.unleased_minutes,
    b.billable_minutes,
    u.used_gpu_hours,
    u.capacity_gpu_hours,
    u.occupancy,
    u.label as usage_label
from book b
left join usage u on u.server_id = b.server_id and u.hour_start = b.hour_start
