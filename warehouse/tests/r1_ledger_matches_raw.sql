-- R1: ledger sums by posting day, entry type and settlement type equal Postgres to the cent.
-- dbt can't reach Postgres, so the reference is the raw change log: the ledger is append-only (I9),
-- so its raw rows are exactly the Postgres rows. Built from source(), not from any model.
with reference as (
    select
        cast(e.posted_at as date) as posted_day,
        e.entry_type,
        s.settlement_type,
        sum(e.amount) as amount
    from {{ source('raw', 'ledger_entry') }} e
    join {{ source('raw', 'settlement') }} s on s.settlement_id = e.settlement_id
    group by 1, 2, 3
),

warehouse as (
    select
        cast(posted_at as date) as posted_day,
        entry_type,
        settlement_type,
        sum(amount) as amount
    from {{ ref('fct_ledger_entry') }}
    group by 1, 2, 3
)

select
    coalesce(r.posted_day, w.posted_day) as posted_day,
    coalesce(r.entry_type, w.entry_type) as entry_type,
    coalesce(r.settlement_type, w.settlement_type) as settlement_type,
    r.amount as postgres_amount,
    w.amount as warehouse_amount
from reference r
full outer join warehouse w
    on w.posted_day = r.posted_day
    and w.entry_type = r.entry_type
    and w.settlement_type = r.settlement_type
where r.amount is null
    or w.amount is null
    or round(r.amount, 2) <> round(w.amount, 2)
