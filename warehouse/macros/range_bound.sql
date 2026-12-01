-- One bound of a Postgres range that DMS wrote as text: ["2026-04-20 00:00:00+00","2026-05-20 00:00:00+00")
-- or [2026-04-01,2026-05-01). bound 1 = lower, 2 = upper. All ranges in the schema are bounded and [) (checked
-- in Postgres), so the brackets carry no information and are dropped.
{% macro range_bound(column, bound, type='timestamptz') -%}
    cast(split_part(translate({{ column }}, '[)"', ''), ',', {{ bound }}) as {{ type }})
{%- endmacro %}
