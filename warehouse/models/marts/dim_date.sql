-- One row per UTC day from the earliest contract start up to (not including) the latest contract end.
-- Limit: 10^4 days (27 years) is the ceiling; raise numbers(4) if a term ever runs longer.
with bounds as (
    select
        cast(min(term_start) as date) as first_day,
        cast(max(term_end) as date) as end_day
    from {{ ref('dim_server') }}
),

days as (
    select cast(dateadd(day, n, b.first_day) as date) as date_day
    from ({{ numbers(4) }}) as nums
    cross join bounds b
    where dateadd(day, n, b.first_day) < b.end_day
)

select
    date_day,
    cast(date_trunc('month', date_day) as date) as month_start,
    extract(year from date_day) as year,
    extract(month from date_day) as month,
    extract(day from date_day) as day_of_month,
    extract(dow from date_day) as day_of_week,   -- 0 = Sunday
    extract(dow from date_day) in (0, 6) as is_weekend
from days
