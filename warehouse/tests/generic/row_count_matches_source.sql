-- R2: a staging model has as many rows per commit day as its raw change-log table. Staging selects
-- every raw row today, so this fails only if a staging model starts filtering or duplicating rows.
{% test row_count_matches_source(model, source_relation) %}

with model_days as (
    select cast(commit_ts as date) as commit_day, count(*) as n
    from {{ model }}
    group by 1
),

source_days as (
    select cast(left(commit_ts, 10) as date) as commit_day, count(*) as n
    from {{ source_relation }}
    group by 1
)

select
    coalesce(m.commit_day, s.commit_day) as commit_day,
    m.n as model_rows,
    s.n as source_rows
from
    model_days m
    full outer join source_days s on s.commit_day = m.commit_day
where
    m.n is null
    or s.n is null
    or m.n != s.n

{% endtest %}

