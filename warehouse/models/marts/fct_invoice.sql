-- Invoice lines with their invoice's current state and the ledger entry each line bills (for B2).
select
    l.invoice_id,
    l.entry_id,
    i.party_id,
    i.payment_instrument_id,
    i.billing_month,
    i.total as invoice_total,
    i.issued_at,
    e.settlement_id,
    e.entry_type,
    e.amount as line_amount
from {{ latest_version(ref('stg_invoice_line'), 'invoice_id, entry_id') }} as l
join {{ ref('invoice_history') }} i on i.invoice_id = l.invoice_id and i.is_current
join {{ ref('fct_ledger_entry') }} e on e.entry_id = l.entry_id
