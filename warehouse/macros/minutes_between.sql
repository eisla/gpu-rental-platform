-- Whole minutes elapsed from a to b. datediff(minute, ...) counts minute boundaries crossed (00:00:59 to
-- 00:01:01 would be 1), so count seconds and divide as integers. datediff rejects timestamptz: both go to UTC timestamp.
{% macro minutes_between(a, b) -%}
    datediff(second, cast({{ a }} as timestamp), cast({{ b }} as timestamp)) / 60
{%- endmacro %}
