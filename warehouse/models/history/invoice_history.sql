-- invoice has no status column, so its versions are draft (total 0) then final (total = its lines).
{{ scd2_history('stg_invoice', 'invoice_id') }}
