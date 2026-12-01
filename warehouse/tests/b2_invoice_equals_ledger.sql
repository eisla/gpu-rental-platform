-- B2: each invoice total equals the party's charge entries for that billing month, and equals the
-- sum of its own lines. The month is the month the settled period starts in (UTC). A month with
-- charges but no invoice, or an invoice with no charges, fails too.
with invoiced as (
    select invoice_id, party_id, billing_month, invoice_total, sum(line_amount) as lines_total
    from {{ ref('fct_invoice') }}
    group by 1, 2, 3, 4
),

charged as (
    select
        party_id,
        cast(date_trunc('month', settled_start) as date) as billing_month,
        sum(amount) as charged
    from {{ ref('fct_ledger_entry') }}
    where entry_type = 'charge'
    group by 1, 2
)

select
    coalesce(i.party_id, c.party_id) as party_id,
    coalesce(i.billing_month, c.billing_month) as billing_month,
    i.invoice_id,
    i.invoice_total,
    i.lines_total,
    c.charged
from invoiced i
full outer join charged c
    on c.party_id = i.party_id and c.billing_month = i.billing_month
where i.invoice_id is null
    or c.party_id is null
    or i.invoice_total <> c.charged
    or i.invoice_total <> i.lines_total
