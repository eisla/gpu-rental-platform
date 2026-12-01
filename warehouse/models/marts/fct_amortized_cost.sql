-- Upfront supply cost spread evenly over each contract's servers and term days. Kept at full
-- precision, not rounded per row, so the rows add up to the upfront amount (B3).
with servers as (
    select
        server_id,
        contract_id,
        upfront_amount,
        cast(term_start as date) as term_start,
        cast(term_end as date) as term_end,
        count(*) over (partition by contract_id) as contract_servers
    from {{ ref('dim_server') }}
)

select
    s.contract_id,
    s.server_id,
    d.date_day,
    cast(
        cast(s.upfront_amount as numeric(38, 18))
        / (s.contract_servers * datediff(day, s.term_start, s.term_end))
    as numeric(30, 18)) as amortized_cost
from servers s
join {{ ref('dim_date') }} d on d.date_day >= s.term_start and d.date_day < s.term_end
