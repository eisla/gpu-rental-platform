-- Inference demand by hour for the selected week (days 109-115): the shape the generator
-- (src/gpu_data/synth.py) gives the prototype's three million inference events. Run from the repo root:
--   uv run duckdb-cli cluster-trace-gpu-v2026/lakehouse.duckdb -c ".read sql/inference_pods_hour.sql"
-- genai: every pod-hour with a genai request; embedding: inference pods of the embedding model.
-- Counted in rows (pod-hours), so a pod that runs on two servers in an hour counts twice.
copy (
    select day, hour, 'genai' as model, count(*) as pods
    from pod_hourly
    where day between 109 and 115 and is_genai_request
    group by all
    union all
    select day, hour, 'embedding', count(*)
    from pod_hourly
    where day between 109 and 115 and model_type_public = 'embedding' and job_type_public like '%inference'
    group by all
    order by day, hour, model
) to 'cluster-trace-gpu-v2026/outputs/inference_pods_hour.csv' (header);
