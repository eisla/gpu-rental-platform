-- Rebuild the lake's tables in Redshift: for each table of each source in models/staging/sources.yml
-- (raw: the DMS change log in raw_cdc; archive: the inference archive in raw_archive), drop it, create
-- it from the declared columns, and COPY every Parquet file under s3://<lake>/<lake_prefix><table>/
-- (the source's meta.lake_prefix). Raw tables get the full-load file and all CDC files below it; the
-- archive table gets one file per day. A replayable copy of the lake, so a full reload each run keeps
-- it identical to S3. All tables go in one transaction: dbt runs each run_query on its own, so a
-- failure partway would otherwise leave them half reloaded.
-- Staging views are late-binding (dbt_project.yml), so dropping a raw table doesn't trip on them.
--   scripts/dbt.sh run-operation load_raw
-- COPY fails on a prefix with no files, so a fresh lake needs one archived day before the first load.
-- Limit: full reload each run; switch to incremental COPY of new prefixes if the lake grows large.
{% macro load_raw() %}
    {% set bucket = env_var('LAKE_BUCKET') %}
    {% set tables = graph.sources.values() | sort(attribute='unique_id') | list %}

    {% set batch %}
        begin;
        {% for src in tables %}
            {% set cols = src.columns.values() | list %}
            {% set prefix = src.config.meta.get('lake_prefix') %}
            {% if cols | length == 0 or not prefix %}
                {{ exceptions.raise_compiler_error('source ' ~ src.source_name ~ '.' ~ src.name ~ ' needs columns and meta.lake_prefix') }}
            {% endif %}
            create schema if not exists {{ src.schema }};
            drop table if exists {{ src.schema }}.{{ src.name }};
            create table {{ src.schema }}.{{ src.name }} (
                {%- for c in cols %}
                {{ c.name }} {{ c.data_type }}{{ ',' if not loop.last }}
                {%- endfor %}
            );
            copy {{ src.schema }}.{{ src.name }}
            from 's3://{{ bucket }}/{{ prefix }}{{ src.name }}/'
            iam_role default
            format as parquet;
        {% endfor %}
        commit;
    {% endset %}
    {% do run_query(batch) %}

    {% for src in tables %}
        {% set n = run_query('select count(*) from ' ~ src.schema ~ '.' ~ src.name).columns[0].values()[0] %}
        {% do log(src.schema ~ '.' ~ src.name ~ ': ' ~ n ~ ' rows', info=true) %}
    {% endfor %}
{% endmacro %}
