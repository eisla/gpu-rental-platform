-- SCD2 versions from a staging change log: one row per insert or update of a key, valid from its
-- commit until the key's next change. A delete is not a version: it only closes the one before it,
-- so a deleted key has no current row. Checked by the scd2 test (tests/generic/scd2.sql).
-- Limit: a key re-inserted after a delete leaves a gap the scd2 test reports; the scenario never deletes.
{% macro scd2_history(staging_model, key) %}

with versions as (
    select
        s.*,
        s.commit_ts as valid_from,
        lead(s.commit_ts) over (partition by s.{{ key }} order by s.commit_ts) as valid_to
    from {{ ref(staging_model) }} as s
)

select
    *,
    valid_to is null as is_current
from versions
where op <> 'D'

{% endmacro %}
