-- fct_inference_hour.charge keeps 10 decimal places: 4-place prices x 1 token / 1M needs them, and the
-- unit test can't see truncation on its own, since dbt casts the expected rows to the model's column types.
select 'charge has scale < 10 or is missing' as problem
where not exists (
    select 1 from svv_columns
    where table_schema = '{{ ref('fct_inference_hour').schema }}'
      and table_name = 'fct_inference_hour'
      and column_name = 'charge'
      and numeric_scale >= 10
)
