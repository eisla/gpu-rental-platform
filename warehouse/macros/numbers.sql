-- 0 .. 10^digits - 1, one row each. Redshift runs generate_series only on the leader node, so it
-- can't feed a table; cross-joined digits can.
{% macro numbers(digits) -%}
    select
        {%- for i in range(digits) %}
        d{{ i }}.n * {{ 10 ** i }}{{ ' +' if not loop.last }}
        {%- endfor %} as n
    from (select 0 as n {%- for v in range(1, 10) %} union all select {{ v }}{% endfor %}) as d0
    {%- for i in range(1, digits) %}
    cross join (select 0 as n {%- for v in range(1, 10) %} union all select {{ v }}{% endfor %}) as d{{ i }}
    {%- endfor %}
{%- endmacro %}
