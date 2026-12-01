-- B1: each contracted server-hour appears once in the book, its state minutes add up to 60,
-- and billable minutes never exceed the leased and scrubbing minutes they are drawn from.
select
    server_id,
    hour_start,
    count(*) as n_rows,
    sum(primary_minutes + re_lease_minutes + scrubbing_minutes + out_of_service_minutes + unleased_minutes) as state_minutes,
    sum(billable_minutes) as billable_minutes
from {{ ref('fct_server_hour') }}
group by server_id, hour_start
having count(*) > 1
    or sum(primary_minutes + re_lease_minutes + scrubbing_minutes + out_of_service_minutes + unleased_minutes) <> 60
    or sum(billable_minutes) > sum(primary_minutes + re_lease_minutes + scrubbing_minutes)
