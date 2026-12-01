-- One row per UTC hour of every day in dim_date.
with hours as (
    select n as hour_of_day
    from ({{ numbers(2) }}) as nums
    where n < 24
)

select
    dateadd(hour, h.hour_of_day, cast(d.date_day as timestamp)) as hour_start,
    d.date_day,
    d.month_start,
    h.hour_of_day
from {{ ref('dim_date') }} d
cross join hours h
