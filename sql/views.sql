-- Views over the raw trace. Source of truth for lakehouse.duckdb; re-apply after any change:
--   uv run duckdb-cli cluster-trace-gpu-v2026/lakehouse.duckdb -c ".read sql/views.sql"   (from the repo root)
-- union_by_name: per-file schemas drift between trace days.

create or replace view job_execution_summary as select * from
    read_parquet('cluster-trace-gpu-v2026/data/asi_opensource_job_execution_summary/*.parquet');

create or replace view server_hourly as select * from
    read_parquet('cluster-trace-gpu-v2026/data/asi_opensource_server_hourly/**/*.parquet',
        hive_partitioning = true,
        hive_types = {'day': 'INTEGER', 'hour': 'INTEGER'},
        union_by_name = true);

create or replace view network_hourly as select * from
    read_parquet('cluster-trace-gpu-v2026/data/asi_opensource_network_hourly/**/*.parquet',
        hive_partitioning = true,
        hive_types = {'day': 'INTEGER', 'hour': 'INTEGER'},
        union_by_name = true);

create or replace view pod_hourly as select * from
    read_parquet('cluster-trace-gpu-v2026/data/asi_opensource_pod_hourly/**/*.parquet',
        hive_partitioning = true,
        hive_types = {'day': 'INTEGER', 'hour': 'INTEGER'},
        union_by_name = true);
