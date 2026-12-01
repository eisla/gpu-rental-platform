-- B3: each supply contract's amortized cost adds up to its upfront amount, to the cent.
-- A contract with no amortized rows fails too.
with contracts as (
    select contract_id, upfront_amount
    from {{ latest_version(ref('stg_supply_contract'), 'contract_id') }} as sc
),

amortized as (
    select contract_id, sum(amortized_cost) as amortized
    from {{ ref('fct_amortized_cost') }}
    group by 1
)

select c.contract_id, c.upfront_amount, a.amortized
from contracts c
left join amortized a on a.contract_id = c.contract_id
where a.amortized is null
    or round(a.amortized, 2) <> round(c.upfront_amount, 2)
