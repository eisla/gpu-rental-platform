-- dim_date has every day of the contract span and dim_hour has 24 hours for each of them,
-- so unique alone can't hide a missing day or hour.
with span as (
    select datediff(day, cast(min(term_start) as date), cast(max(term_end) as date)) as expected_days
    from {{ ref('dim_server') }}
),

actual as (
    select
        (select count(*) from {{ ref('dim_date') }}) as days,
        (select count(*) from {{ ref('dim_hour') }}) as hours
)

select s.expected_days, a.days, a.hours
from span s
cross join actual a
where a.days <> s.expected_days
    or a.hours <> 24 * s.expected_days
