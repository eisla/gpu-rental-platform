-- Accumulating snapshot: one row per listing, how it closed and how much of it was rented.
-- minutes_to_close runs from creation to the first non-open version. Both ends are pipeline time: created_at is a
-- Postgres default and closed_at a commit time from the log. A replayed week runs in seconds, so it
-- measures the replay, not time to take; use offer_start and offer_end for the listing's window.
-- Rented minutes are the taking lease's period inside the offer window; a cancelled lease rents none.
with closed as (
    select listing_id, min(case when status <> 'open' then valid_from end) as closed_at
    from {{ ref('listing_history') }}
    group by 1
),

taken as (
    select listing_id, lease_id, status as lease_status, period_start, period_end
    from {{ ref('dim_lease') }}
    where is_current and listing_id is not null
)

select
    li.listing_id,
    li.server_id,
    li.holder_id,
    li.holder_lease_id,
    li.lease_type,
    li.price_per_min,
    li.all_or_nothing,
    li.offer_start,
    li.offer_end,
    li.expires_at,
    li.status,
    li.created_at,
    c.closed_at,
    datediff(second, cast(li.created_at as timestamp), cast(c.closed_at as timestamp)) / 60.0 as minutes_to_close,
    {{ minutes_between('li.offer_start', 'li.offer_end') }} as listed_minutes,
    t.lease_id,
    case
        when t.lease_id is null or t.lease_status = 'cancelled' then 0
        else greatest(0, {{ minutes_between('greatest(t.period_start, li.offer_start)', 'least(t.period_end, li.offer_end)') }})
    end as rented_minutes
from {{ ref('listing_history') }} li
join closed c on c.listing_id = li.listing_id
left join taken t on t.listing_id = li.listing_id
where li.is_current
