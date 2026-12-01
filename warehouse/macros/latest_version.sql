-- The current row of each key in a staging change log: rank versions newest first, keep the newest,
-- then drop it if it is a delete. The order matters: filtering deletes first would bring a deleted
-- key back as its last surviving version.
--   from {{ latest_version(ref('stg_server'), 'server_id') }} as s
{% macro latest_version(model, key) %}
(
    select *
    from (
        select v.*, row_number() over (partition by {{ key }} order by commit_ts desc) as version_rank
        from {{ model }} as v
    ) as ranked
    where version_rank = 1 and op <> 'D'
)
{% endmacro %}
