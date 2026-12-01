-- SCD2 shape for one history model: returns one row per broken rule, naming the rule.
--   valid_from < valid_to; versions of a key are contiguous (no gap, no overlap)
--   is_current exactly when valid_to is null; at most one current row per key
-- A deleted key has no current row: its last version is closed at the delete
{% test scd2(model, key) %}

with versions as (
    select
        {{ key }} as key_value,
        valid_from,
        valid_to,
        is_current,
        lead(valid_from) over (partition by {{ key }} order by valid_from) as next_valid_from
    from {{ model }}
)

select 'valid_from not before valid_to' as failure, key_value, valid_from
from versions
where valid_to is not null and valid_from >= valid_to

union all
select 'gap or overlap with next version', key_value, valid_from
from versions
where next_valid_from is not null and (valid_to is null or valid_to <> next_valid_from)

union all
select 'is_current disagrees with valid_to', key_value, valid_from
from versions
where is_current != (valid_to is null)

union all
select 'more than one current row', key_value, min(valid_from)
from versions
where is_current
group by key_value
having count(*) > 1

{% endtest %}

