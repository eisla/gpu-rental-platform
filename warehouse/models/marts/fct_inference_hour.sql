-- Inference by customer, server, model and UTC hour (design.md, archive #12). The charge is the
-- settle_inference() formula, tokens x price per million, unrounded: the ledger rounds each
-- customer-day to 4 places, so round(sum(charge), 4) per customer and day equals it exactly.
-- Redshift sets a division's scale from its operands and can cut decimals off, so the sum is scaled
-- by 0.000001 instead of divided: numeric(24,4) x numeric(7,6) is exact at scale 10, which a 4-place
-- price on 1 token needs (fct_inference_hour_charge_scale checks the column keeps it).
-- Limit: every event is priced at the current price; prices never changed in the prototype. When
-- they do, price each event at the version in force at event_ts (stg_inference_price is a change log),
-- or the customer-day reconciliation fails after the change.
with price as (
    select model, input_per_mtok, output_per_mtok
    from {{ latest_version(ref('stg_inference_price'), 'model') }} as p
)

select
    e.customer_id,
    e.server_id,
    e.model,
    date_trunc('hour', e.event_ts at time zone 'UTC') as hour_start,   -- UTC wall-clock hour, whatever the session zone
    count(*) as events,
    sum(e.input_tokens) as input_tokens,
    sum(e.output_tokens) as output_tokens,
    cast(cast(sum(e.input_tokens * p.input_per_mtok + e.output_tokens * p.output_per_mtok) as numeric(24, 4))
         * 0.000001 as numeric(24, 10)) as charge
from {{ ref('stg_inference_event') }} e
join price p on p.model = e.model
group by 1, 2, 3, 4
