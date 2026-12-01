-- R3: inference events by UTC day equal the archive: rows, input and output tokens.
-- The archive is the export archive_inference_day() verified before the drop, so it stands in for Postgres.
with reference as (
    select
        cast(event_ts as date) as event_day,
        count(*) as events,
        sum(input_tokens) as input_tokens,
        sum(output_tokens) as output_tokens
    from {{ source('archive', 'inference_event') }}
    group by 1
),

warehouse as (
    select
        cast(hour_start as date) as event_day,
        sum(events) as events,
        sum(input_tokens) as input_tokens,
        sum(output_tokens) as output_tokens
    from {{ ref('fct_inference_hour') }}
    group by 1
)

select
    coalesce(r.event_day, w.event_day) as event_day,
    r.events as archive_events,
    w.events as warehouse_events,
    r.input_tokens as archive_input_tokens,
    w.input_tokens as warehouse_input_tokens,
    r.output_tokens as archive_output_tokens,
    w.output_tokens as warehouse_output_tokens
from reference r
full outer join warehouse w on w.event_day = r.event_day
where r.event_day is null
    or w.event_day is null
    or r.events <> w.events
    or r.input_tokens <> w.input_tokens
    or r.output_tokens <> w.output_tokens
