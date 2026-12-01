-- Use +schema as the schema name (staging, history, marts), not dbt's default <target>_<schema>.
{% macro generate_schema_name(custom_schema_name, node) -%}
    {{ custom_schema_name | trim if custom_schema_name else target.schema }}
{%- endmacro %}
