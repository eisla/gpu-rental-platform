# Re-leasing GPU Capacity

A working data prototype for a GPU marketplace where customers who lease servers can re-lease the time they aren't using. It runs on a real week of usage from the public [Alibaba GPU cluster trace](https://github.com/alibaba/clusterdata).

When an owner can re-list capacity they lease, every server-minute has more than one claim on it. The model has to make bad states impossible, not just reportable. So:

- **Postgres decides.** Sixteen tables; thirteen rules enforced by constraints and triggers (one holder per minute, no access before a scrub, every settlement balances, an append-only ledger). A bad write is refused with the rule it broke.
- **The lake remembers.** Every production change flows to S3 by CDC; closed days of inference events are archived there as Parquet and dropped from Postgres.
- **The warehouse explains.** dbt on Redshift builds SCD2 history, a star of facts and dimensions, and an economics view, and checks that its numbers match production: 193 of 193 models and tests pass.

**The deck:** [`docs/releasing-prototype/deck/releasing-deck.html`](docs/releasing-prototype/deck/releasing-deck.html). Download it and open it in a browser; arrow keys move between slides. Or read the [PDF](docs/releasing-prototype/deck/releasing-deck.pdf), one slide a page. Every slide links its evidence back into this repo.

## What's real and what's synthetic

| Real | Synthetic |
|---|---|
| Hourly GPU usage of 10 A100 servers over one week (trace days 109–115, shown as 20–26 April 2026), picked by a fixed rule for a mix of busy, idle and shifting | Suppliers, contracts, customers, payment methods, leases, listings, hardware events and scripted incidents ([`stories.md`](docs/releasing-prototype/stories.md)); three million inference events shaped by the trace's hourly genai and embedding requests |

Prices are illustrative. The selection rule, and the trace's one data-quality failure (5.8% of server-hours report more GPU use than the server has), are in [`design.md`](docs/releasing-prototype/design.md#the-real-data).

## Read

| | |
|---|---|
| [`design.md`](docs/releasing-prototype/design.md) | Scope, the rules, the data model, lake and warehouse, the archive, and every decision with the alternative not taken |
| [`stories.md`](docs/releasing-prototype/stories.md) | The scripted week: who does what, when, and what it costs, to the cent |
| [`evidence.md`](docs/releasing-prototype/evidence.md) | What was run and what it showed: live integrity errors, query plans, retention, the archive, the warehouse checks |
| [`domain-language.md`](docs/releasing-prototype/domain-language.md) | The vocabulary |

## Layout

| Path | What |
|---|---|
| `sql/schema.sql` | The production model: tables, constraints, triggers, settlement and archive functions |
| `sql/tests/`, `sql/checks/` | Invariant, settlement, partition and archive tests; batch checks and the story amounts |
| `sql/demo/` | Story 2 replayed step by step, and six bad writes refused live |
| `sql/evidence/` | Partitioned vs flat plans; DELETE vs DETACH + DROP |
| `sql/select_servers.sql`, `sql/views.sql` | The server selection and its hourly extract, over DuckDB views of the trace |
| `src/gpu_data/` | The week's generator (`synth.py`) and the archive job (`archive.py`) |
| `warehouse/` | dbt: staging, SCD2 history, marts, the economics view, and the checks |
| `infra/` | Terraform: S3 lake, RDS, DMS, Redshift Serverless, an SSM jump host |
| `scripts/` | Local runs, the warehouse run, the deck's graphics and its link check |
| `tests/` | Python tests for the generator, the archive job and the deck tooling |

## Run it

Needs [uv](https://docs.astral.sh/uv/), Docker, and the trace.

1. **The trace.** Download `cluster-trace-gpu-v2026` from the [Alibaba clusterdata repo](https://github.com/alibaba/clusterdata) into `cluster-trace-gpu-v2026/data/` (gitignored).
2. **The extracts.** Build the DuckDB views, select the servers and write their hourly extract, then the hourly inference demand the generator follows:
   ```sh
   uv run duckdb-cli cluster-trace-gpu-v2026/lakehouse.duckdb -c ".read sql/views.sql" -c ".read sql/select_servers.sql" -c ".read sql/inference_pods_hour.sql"
   ```
3. **Postgres.** Start a local Postgres 17 container named `pg17`:
   ```sh
   docker run -d --name pg17 -e POSTGRES_HOST_AUTH_METHOD=trust postgres:17
   ```
4. **The week.** Generate, load, settle and invoice it, then run every SQL test and check:
   ```sh
   scripts/m5_local.sh
   ```
5. **Partitioning, retention, the archive and the demo.** Writes its evidence to `cluster-trace-gpu-v2026/outputs/m6/`. The archive step uploads to the S3 lake in `infra/` (`LAKE_BUCKET`, or the bucket from its Terraform output):
   ```sh
   scripts/m6_local.sh
   ```
6. **Python tests:** `uv run python -m unittest discover tests`

The warehouse needs AWS: `infra/` creates the lake, RDS with logical replication, DMS and Redshift Serverless, and `scripts/m6_warehouse.sh` loads the lake and runs `dbt build` through the jump host. It costs money while it's up; `cdc_enabled = false` and `terraform destroy` take it down.

## Designed, not built

Reverse ETL of warehouse features back into production (for example, per-server idle probability to price listings), per-GPU tenancy, pricing policy, a relisting fee, and deeper re-leasing chains. Each fits the model without a redesign; see [`design.md`](docs/releasing-prototype/design.md#designed-not-built).
