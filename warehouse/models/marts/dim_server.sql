-- Current server with its supply contract. Reference data: the latest version is enough.
select
    s.server_id,
    s.cluster_id,
    s.gpu_spec,
    s.gpu_count,
    s.available_from,
    s.contract_id,
    c.supplier_id,
    c.term_start,
    c.term_end,
    c.upfront_amount
from {{ latest_version(ref('stg_server'), 'server_id') }} as s
join {{ latest_version(ref('stg_supply_contract'), 'contract_id') }} as c on c.contract_id = s.contract_id
