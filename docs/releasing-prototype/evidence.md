# Evidence: What Was Run and What It Showed

Every figure on the deck comes from a run recorded here. Generated output (plans, transcripts, extracts) is not in git; the commands that produce it are, and each section says which one. Why the system is built this way: [`design.md`](design.md). The scripted week: [`stories.md`](stories.md).

## Contents

1. [The week, settled](#the-week-settled)
2. [Integrity, live](#integrity-live)
3. [The demo](#the-demo)
4. [Partitioning: partitioned vs flat](#partitioning-partitioned-vs-flat)
5. [Retention: DELETE vs DETACH + DROP](#retention-delete-vs-detach--drop)
6. [Archive: the whole week to the lake](#archive-the-whole-week-to-the-lake)
7. [Warehouse: reports match production](#warehouse-reports-match-production)
8. [The real week](#the-real-week)
9. [Tests](#tests)

## The week, settled

`scripts/m5_local.sh` builds the week on a local Postgres 17: schema, generated commercial rows and three million inference events, settlements and April invoices, then every test and check. It was also loaded once on RDS with DMS running, to feed the lake.

- **Story amounts:** [`sql/checks/story_amounts.sql`](../../sql/checks/story_amounts.sql) matches every customer's settlements and invoice to [`stories.md`](stories.md), to the cent: 12 customers and 14 inference customer-days.
- **Invariants and batch checks:** I1–I14 and B1–B4 pass.
- **Inference:** 2,999,998 events in 7 daily partitions; the default partition is empty.

| Day (UTC) | Partition | Events |
|---|---|---|
| Mon 20 Apr | `inference_event_20260420` | 411,887 |
| Tue 21 | `inference_event_20260421` | 425,094 |
| Wed 22 | `inference_event_20260422` | 443,365 |
| Thu 23 | `inference_event_20260423` | 450,744 |
| Fri 24 | `inference_event_20260424` | 434,385 |
| Sat 25 | `inference_event_20260425` | 412,069 |
| Sun 26 | `inference_event_20260426` | 422,454 |

One settlement per customer and day: 14 for the week, $2,161.97 of take. Example: inference customer 1 on Monday 20 April, charge $148.0074 at the price table (per million tokens: genai $0.50 in, $1.50 out; embedding $0.10 in), all of it take.

## Integrity, live

[`sql/demo/integrity.sql`](../../sql/demo/integrity.sql), run after the demo on its database. Two accepted setup writes, then six refused:

| Rule | Bad write | Error |
|---|---|---|
| I1 | The Platform takes S6 while P holds it | `conflicting key value violates exclusion constraint "i1_one_holder"` |
| I5 | S gets access on 04-27 with no scrub after P's revoke | `I5: no completed scrub on S6 between revoke at 2026-04-27 00:00:00+00 and grant at 2026-04-27 00:00:00+00` |
| I7 | Decommission S6 from service without the contract ending | `I7: in_service -> decommissioned requires reason contract_end` |
| I10 | Charge S $10.00 with no credit or take | `I10: settlement 14 does not balance: charge 10.0000 vs lessor credit + take 0` |
| I11 | Charge P's lease for 04-20 again | `conflicting key value violates exclusion constraint "i11_lease_once"` |
| Append-only | Edit a posted ledger entry | `append-only: ledger_entry rows cannot be updated or deleted` |

All 13 database rules are tested in [`sql/tests/invariants.sql`](../../sql/tests/invariants.sql).

## The demo

[`sql/demo/story2.sql`](../../sql/demo/story2.sql): story 2 on a fresh database with only the schema and story 2's parties, contract and server S6 at $0.05 a minute. Twelve numbered steps, each a write and the query that shows its effect: list and take; hand over and settle; re-list; re-lease (take 25%); revoke, scrub and grant; settle the re-lease; two more days and P's new card; maintenance 08:00–14:00 on 04-24; refunds; the rest of the week; April invoices. The closing check ([`sql/demo/story2_check.sql`](../../sql/demo/story2_check.sql)) passes all 13 settlements and 4 totals: S pays $268.50, P pays $486.00 and is credited $201.375, and the Platform nets $553.125.

Run by `scripts/m6_local.sh`.

## Partitioning: partitioned vs flat

[`sql/evidence/partitioning.sql`](../../sql/evidence/partitioning.sql) on the full week. Local Docker PostgreSQL 17.12, `shared_buffers` 128 MB, JIT off, 2 parallel workers; 2,999,998 events, 7 daily partitions. One warm-up, then the median of 5 runs of EXPLAIN (ANALYZE, BUFFERS). Q1's customer is the busiest on 04-22.

| Query | Table | Median ms | Min–max ms | Buffers |
|---|---|---|---|---|
| Q1: one customer, one day (`settle_inference()`'s query) | partitioned | 31.21 | 31.07–31.37 | 6,475 |
| Q1 | flat | 41.09 | 40.58–44.57 | 8,116 |
| Q2: two hours, all customers | partitioned | 3.63 | 3.57–3.75 | 766 |
| Q2 | flat | 3.15 | 3.08–3.16 | 716 |

Size: partitioned 454 MB, flat 425 MB (one index per partition).

- **Q1:** pruning leaves one partition, read whole by a parallel sequential scan. The flat table does a bitmap index scan over the day's 443,365 rows, then the heap. Partitioned: 20% fewer buffers, 24% faster.
- **Q2:** both do a bitmap index scan over the same 562 heap pages. Flat is slightly faster: its single index is denser per row.
- The flat copy is vacuumed, the partitions only analyzed; that favours the flat table, so the partitioned win is, if anything, understated.
- As expected, the read win is modest and only where a query reads a whole day. Q2 would not separate at any scale: both tables use the same time-leading index.

## Retention: DELETE vs DETACH + DROP

[`sql/evidence/retention.sql`](../../sql/evidence/retention.sql) removes 04-21 (425,094 rows) from throwaway copies, with a CHECKPOINT before each step. WAL is measured from `pg_current_wal_insert_lsn()` before and after.

| Step | ms | WAL | Size after (before: flat 425 MB, partitioned 426 MB) | Dead tuples after |
|---|---|---|---|---|
| Flat: DELETE one day | 133.7 | 70 MB | 425 MB | 425,094 |
| Flat: VACUUM after it | 52.7 | 16 MB | 425 MB | 0 |
| Partitioned: DETACH + DROP | 5.8 | 144 kB | 365 MB | 0 |

- DELETE writes WAL for every row and leaves 425,094 dead tuples until VACUUM, which writes another 16 MB. The table stays 425 MB: the space is reusable inside the table but not returned to the OS.
- DETACH + DROP is a catalog change: about 610 times less WAL (144 kB against 87 MB) and about 32 times faster than DELETE + VACUUM (5.8 ms against 186.4 ms). The day's 61 MB go back to the OS at commit.
- `DETACH PARTITION ... CONCURRENTLY` with a default partition in place fails with `cannot detach partitions concurrently when a default partition exists`, which is why the job uses a plain DETACH.

## Archive: the whole week to the lake

`scripts/m6_local.sh` rebuilds the week, then runs `uv run python -m gpu_data.archive --as-of 2026-04-27` and `--as-of 2026-04-29`, with the batch checks after each. Each day was exported, read back by DuckDB and verified against Postgres (rows, input and output token sums, first and last event), uploaded, checked by size, and dropped by `archive_inference_day()`.

| Day | Rows | Input tokens | Output tokens | Parquet bytes | Run |
|---|---|---|---|---|---|
| 2026-04-20 | 411,887 | 310,889,773 | 94,980,049 | 3,457,359 | as of 04-27 |
| 2026-04-21 | 425,094 | 322,081,377 | 98,099,063 | 3,804,962 | as of 04-27 |
| 2026-04-22 | 443,365 | 336,462,788 | 103,207,144 | 4,098,399 | as of 04-27 |
| 2026-04-23 | 450,744 | 342,581,630 | 105,139,818 | 4,147,613 | as of 04-27 |
| 2026-04-24 | 434,385 | 328,951,688 | 100,584,066 | 3,825,198 | as of 04-27 |
| 2026-04-25 | 412,069 | 311,136,748 | 95,476,226 | 3,530,019 | as of 04-29 |
| 2026-04-26 | 422,454 | 319,965,014 | 97,799,769 | 3,597,736 | as of 04-29 |
| **Week** | **2,999,998** | | | **26,461,286** (25 MB) | |

- Keys: `archive/inference_event/day=YYYY-MM-DD/part-0.parquet`; the manifest (`inference_archive`) holds the same seven rows, totals and keys.
- After the first run, 04-25, 04-26 and the default partition stayed in Postgres (the hot window); after the second, only the empty default. A1, A2, B1–B4 and I14 passed after both runs.
- A day is about 60 MB in Postgres (table and index) and 3.5–4.1 MB as zstd Parquet, about 16 times smaller. S3 cost of the week: under $0.001 a month.

## Warehouse: reports match production

`scripts/m6_warehouse.sh`, through the Redshift tunnel: `dbt run-operation load_raw` (the change log and the archive), then `dbt build`: **193 of 193** models and tests pass.

| Check | Postgres | Warehouse |
|---|---|---|
| B1 every contracted server-minute counted once | pass | pass |
| B2 invoices equal the ledger | pass | pass: 14 of 14 invoices equal Postgres |
| B3 amortized cost adds up to each contract | pass | pass |
| B4 every supply contract covers a server | pass | n/a |
| R1 the ledger matches the change log | n/a | pass |
| R3 inference matches the archive, rows and tokens by day | n/a | pass: 7 of 7 days |
| Inference take equals the ledger | n/a | pass: 14 of 14 customer-days |
| A1, A2 the archive: no strays, every settled day kept or archived | pass | n/a |

- History is built from the change log, not snapshots: 47 versions of the week's 15 leases, in commit order.
- Parquet `timestamptz` lands as `timestamp with time zone`; per-day rows and input tokens in the warehouse equal the Postgres manifest for all seven days.
- `fct_inference_hour`: 1,052 rows. Per customer-day, the warehouse charge equals the ledger exactly after rounding to 4 places. Over the week the unrounded warehouse total is $2,161.9720743 against the ledger's $2,161.9722, inside the stated bound of $0.0007 (0.00005 × 14 customer-days).

Inference take by server, April (story 3):

| Server | Inference take | Lease money (revenue + take + refunds) | Amortized cost | Margin |
|---|---|---|---|---|
| S4 | $1,543.36 | $0.00 | $8,219.18 | −$6,675.82 |
| S5 | $618.61 | $216.00 | $8,219.18 | −$7,384.57 |

The margins are negative by construction: one simulated week of revenue against the whole month's cost, at illustrative prices.

## The real week

[`sql/select_servers.sql`](../../sql/select_servers.sql) picks the 10 servers ([`design.md`](design.md#server-selection)); the deck's heatmap is drawn from its extract by [`scripts/story_timeline.py`](../../scripts/story_timeline.py).

- 1,680 server-hours (10 × 168). 51% of the GPU-hours went unused; 826 server-hours were fully idle. The servers were picked for a mix of busy, idle and shifting, so this is the shape of the problem, not the trace's average.
- 17 of the 1,680 server-hours report more GPU use than the server has (6 on S1, 10 on S2, 1 on S8): data-quality check DQ2, capped and never billed.

## Tests

| Suite | Run | Covers |
|---|---|---|
| [`sql/tests/invariants.sql`](../../sql/tests/invariants.sql) | psql, one rolled-back transaction | I1–I13: each rule refuses a bad write and accepts a good one |
| [`sql/tests/settlement.sql`](../../sql/tests/settlement.sql) | psql | `settle_lease()`, `refund_lease()`, `settle_inference()` against story 2's amounts; settling twice fails |
| [`sql/tests/partitions.sql`](../../sql/tests/partitions.sql) | psql | Daily partitions, safe to rerun |
| [`sql/tests/archive.sql`](../../sql/tests/archive.sql) | psql | `archive_inference_day()` refuses wrong totals, an unsettled day, strays and a second run; with correct totals it drops the day and writes the manifest |
| [`tests/`](../../tests/) | `uv run python -m unittest` | The generator (same seed, same week; no overlaps; trace-shaped traffic), the archive job, the deck graphics and the deck check |
| `warehouse/` | `dbt build` | Generic and singular tests: SCD2 shape, B1–B3, R1, R3, inference take, the economics view's known answers |

`uv run python scripts/deck_check.py` fails on a placeholder, an empty graphic, an Evidence path git doesn't track, or a dead link in the deck; it passes.
