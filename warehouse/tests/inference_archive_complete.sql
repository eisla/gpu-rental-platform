-- Every customer-day with an inference settlement, up to the latest archived day, has its events in the
-- archive: no gaps. Once a day leaves Postgres the archive is the only copy; later days are still hot.
with settled as (
    select distinct customer_id, cast(settled_start as date) as settled_day
    from {{ ref('fct_ledger_entry') }}
    where settlement_type = 'inference' and entry_type = 'charge'
      and cast(settled_start as date) <= (select max(cast(event_ts as date)) from {{ source('archive', 'inference_event') }})
),

archived as (
    select distinct customer_id, cast(event_ts as date) as event_day
    from {{ source('archive', 'inference_event') }}
)

select s.customer_id, s.settled_day
from settled s
left join archived a on a.customer_id = s.customer_id and a.event_day = s.settled_day
where a.customer_id is null
