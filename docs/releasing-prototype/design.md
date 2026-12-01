# Design: Re-leasing GPU Capacity

A GPU platform buys server capacity from suppliers and leases it to customers. **Re-leasing** lets a customer who holds a lease (an owner) offer the time they aren't using to someone else (a renter), through the platform. One lease becomes a chain, and every server-minute can have more than one claim on it. This prototype is the data architecture for that: a production database that makes bad states impossible, a lake that keeps every change, and a warehouse whose numbers match production.

**Postgres decides, the lake remembers, the warehouse explains.**

Vocabulary: [`domain-language.md`](domain-language.md). The scripted week: [`stories.md`](stories.md). Measured results: [`evidence.md`](evidence.md).

## Contents

1. [Scope](#scope)
2. [State and money](#state-and-money)
3. [Invariants](#invariants)
4. [The data model](#the-data-model)
5. [Lake and warehouse](#lake-and-warehouse)
6. [Inference, volume and the archive](#inference-volume-and-the-archive)
7. [The real data](#the-real-data)
8. [Designed, not built](#designed-not-built)
9. [Directions](#directions)

## Scope

| | Built | Left for later |
|---|---|---|
| Leasing unit | **Whole servers.** One level of re-leasing: a primary lease and one re-lease | Per-GPU leases, isolation mode, GPU groups, GPU scrubbing, network isolation. The model leaves room for them |
| Data | **Real:** hourly server usage from the public [Alibaba GPU cluster trace](https://github.com/alibaba/clusterdata), as the backdrop. **Synthetic:** suppliers, supply contracts, customers, payment methods, leases, listings, hardware events, scripted incidents, and inference traffic shaped by the trace | More servers, more weeks |
| Products | Fixed and spot leases, re-leases, and inference on the Platform's own capacity, billed through one ledger | |
| Analytics | Every production change to an S3 lake by CDC; SCD2 history and marts in dbt on Redshift; the same checks on both sides | Kafka (no second consumer yet); reverse ETL of warehouse features back into production |

Prices are illustrative: $0.05 a server-minute for a fixed lease, $0.04 for spot.

## State and money

### Three state layers

- **Hardware lifecycle**, stored as timestamped events: initializing → in service; in service → scrubbing on a tenant change → in service (or maintenance if the scrub fails); in service ↔ maintenance; maintenance → decommissioned (manual); any state → decommissioned at supply-contract end. Decommissioned is terminal: bringing hardware back is a new contract with new IDs.
- **Commercial**, status columns guarded by triggers:
  - Listing: open → taken | withdrawn | expired. A listing offers spot or fixed; it covers the holder's remaining lease or a fixed window, and can be all-or-nothing. A partly taken listing closes, and the holder re-lists the remainder.
  - Lease: pending handover → active → ended, or pending handover → cancelled when the handover fails. It ends at term, by the lessee (spot), by a lessor recall (spot, 30 minutes' notice), or by a manual decommission mid-lease. Inference runs under the Platform's own spot lease.
  - Handover is the Platform's tacit approval: revoke the old holder's access, scrub, grant the new holder's.
  - Maintenance doesn't change lease state; the hardware layer marks the time not billable.
- **Activity:** idle or working, from real usage.

Diagrams of all three machines are on the deck's state slide.

### Money

- The supplier is paid upfront; the cost is amortized over the contract.
- The owner sets the renter's price, and is credited only for minutes actually rented and billed.
- The Platform's take is the spread, stored on each lease (illustrative: 25%). On a primary lease the take is 0 and the lessor credit is the Platform's revenue.
- Billing is per minute, settled per lease interval and invoiced monthly, net of refunds. Fixed leases are charged daily in advance; spot leases in arrears, once, when they end.
- **Billable minutes** = lease minutes − out-of-service minutes (maintenance, planned or unplanned). A scrub inside a holder's active lease is billable to that holder, so the relister pays for re-lease handovers.
- Unplanned maintenance is the Platform's risk: the renter is refunded for lost time; the owner is refunded their own charge but not the credit they would have earned.
- Pricing policies live in the application, not the database: the price cap (a re-lease at most the Platform's rate) and spot priced below fixed.

## Invariants

**Enforced by Postgres**, each by a constraint or trigger in [`sql/schema.sql`](../../sql/schema.sql) and tested in [`sql/tests/invariants.sql`](../../sql/tests/invariants.sql):

| # | Rule | Enforced by |
|---|---|---|
| I1 | A server has one holder per minute: no overlapping leases at the same level | Exclusion constraint on (`server_id`, `level`, `period`), ignoring cancelled leases |
| I2 | A lease can't end after its parent lease or the supply contract | Trigger |
| I3 | Only fixed leases can be re-leased, one level deep | Check on `level`; trigger on the parent |
| I4 | A lease fits inside its listing window, and equals it if the listing is all-or-nothing | Trigger |
| I5 | No access for a new holder until a scrub completes after the previous holder's revoke | Trigger on `access_grant` |
| I6 | Access exists only during an active lease | Trigger |
| I7 | Hardware moves only along allowed transitions; decommissioned is terminal | FK to `allowed_transition`, plus a trigger on the latest state |
| I8 | No active lease on a decommissioned server or outside its supply contract | Triggers on lease and hardware event |
| I9 | The ledger is append-only; corrections are new entries | Update and delete revoked, plus a trigger |
| I10 | Every settlement balances: charge = lessor credit + take | Deferred constraint trigger, checked at commit |
| I11 | Settling the same interval twice doesn't post twice | Exclusion constraint per settlement type, on overlapping periods |
| I12 | Refunds can't exceed charges for the same lease and period | Trigger |
| I13 | No lease without a valid customer and a payment method valid at creation | Trigger at insert |
| I14 | Every inference event falls inside a Platform capacity lease | Batch check |

**Batch checks** after each load ([`sql/checks/batch_checks.sql`](../../sql/checks/batch_checks.sql)): B1, every contracted server-minute counted exactly once; B2, invoices equal the ledger; B3, amortized cost adds up to each contract; B4, every supply contract covers a server; A1, the default inference partition is empty; A2, every settled inference day is still in Postgres or in the archive manifest.

**Warehouse checks** (dbt tests): B1–B3 again on the marts; R1, the ledger matches the change log; R3, inference matches the archive by day; inference take equals the ledger per customer-day.

## The data model

Sixteen tables in five groups. The ERD is on the deck (drawn by [`scripts/erd.py`](../../scripts/erd.py)); the DDL is [`sql/schema.sql`](../../sql/schema.sql).

| Group | Tables |
|---|---|
| Parties | `party` (the Platform, customers, suppliers), `payment_instrument` |
| Hardware | `supply_contract`, `server`, `hardware_event`, `allowed_transition`, `usage_hour` |
| Commercial | `listing`, `lease`, `access_grant` |
| Money | `settlement`, `ledger_entry`, `invoice`, `invoice_line` |
| Inference | `inference_event` (partitioned by day), `inference_price` |

Notes:

- **Same server, declaratively.** Composite FKs (`parent_lease_id`, `server_id`) and (`listing_id`, `server_id`) keep a re-lease and its listing on their parent's server.
- **Handover** is not a table: it is the old grant's `revoked_at`, the scrub event and the new grant, ordered through `scrub_event_id`.
- **Current hardware state** is a view: the latest event per server.
- **An inference event's lease** is derived (the Platform's capacity lease on that server at that time), not stored.

**Types.** `timestamptz` throughout; periods are `tstzrange`, half-open `[)`, so adjacent leases don't overlap; whole minutes enforced by checks. Money is `numeric(14,4)`, never float. Rates are `numeric(7,6)` per minute.

### Model decisions and paths not taken

| # | Decision | Alternative not taken | Why |
|---|---|---|---|
| 1 | One `party` table for the Platform, customers and suppliers | Separate tables, with the Platform implicit | Leases, contracts and ledger entries all point at one FK with no nulls; the Platform needs an account for its take |
| 2 | Owner and renter are roles derived from the lease | A role column on the customer | The same customer is an owner on one lease and a renter on another |
| 3 | `server_id` is the trace hash | A surrogate key | Simplest for 10 servers on one contract each. Limit: the same machine can't return on a second contract with a new ID, which a real fleet needs |
| 4 | The supply contract is its own entity, covering one or more servers | Contract dates on the server | A contract is a fleet purchase with its own supplier, payment and amortization; its term is the ceiling for I2 and I8 |
| 5 | Current hardware state is a view over events | A pointer on the server | A pointer is a circular FK and goes stale if a write misses it |
| 6 | Three event tables: `hardware_event`, `usage_hour`, `inference_event` | One asset-events table | Different grains, sources and volumes. I7 needs transitions only; only inference needs partitioning |
| 7 | Listing (offer) and lease (agreement) are separate; only the lease names the lessee | Lessee and contract time on the listing | One source for who rented what |
| 8 | Hardware state is an event log; lease and listing state are status columns guarded by triggers | A `lease_event` table | I7 checks transitions; nothing else needs lease history beyond its timestamps |
| 9 | No handover table | An explicit handover row | Each fact already exists; `scrub_event_id` orders them for I5 |
| 10 | The table is `access_grant`; "entitlement" is the word for what a lease grants | One `entitlement` table | The right (the lease) and the credentials diverge during handover and recall notice, which is where I5 and I6 live |
| 11 | Composite FKs keep a re-lease and its listing on the parent's server | Triggers | Enforced declaratively |
| 12 | Inference runs under an explicit Platform spot lease | The Platform holds unleased servers implicitly | I1 then stops an owner lease colliding with inference, and B1 has a row to count inference time against |
| 13 | An inference event's lease is derived, not stored | A `lease_id` on each event | One lease serves millions of requests; a stored link can go stale if a lease is corrected |
| 14 | Every ledger entry belongs to a settlement, supplier payments included | A nullable `settlement_id` | One path for all money; I11 covers supply payments too |
| 15 | I11 is an exclusion constraint on overlapping periods | A unique key on (source, period) | A unique key misses overlapping but unequal periods |
| 16 | Contract end decommissions from any state | Only from in service | The right to the hardware ends with the contract, whatever its state |
| 17 | A manual decommission mid-lease ends the lease with reason `decommissioned` | Blocking the decommission | I2 already ends every lease by contract end, so only the manual case remains. Blocking would leave a broken server under lease |
| 18 | A failed handover cancels the lease | Ended with reason `handover_failed` | The lease never started; cancelled also frees the slot in I1 |
| 19 | When its lease is cancelled, a listing stays taken and the holder lists again | taken → open | A rare case doesn't justify a state edge |
| 20 | Planned maintenance can overlap a lease and isn't billable | Planned maintenance can't overlap, or is billable | Planned and unplanned bill the same; the reason is a reporting label |
| 21 | Billable = lease − maintenance, so the relister pays for scrubs inside their lease | The Platform absorbs every scrub, or a flat relisting fee | Cost causation: the scrub exists because the holder relisted. Reuses time-based billing; the relisting fee stays a pricing lever |
| 22 | Inference runs on Platform capacity only | Inference on capacity an owner relisted | Keeps inference settlements to two legs (charge = take) |
| 23 | Amortization is a view | Amortization ledger entries | Derived from the contract; B3 checks it |
| 24 | A contract covers at least one server, checked in batch (B4) | A deferred constraint trigger | Contracts load in bulk with their servers |
| 25 | The inference primary key includes `event_ts` | `event_id` alone | Postgres requires the partition key in a partitioned table's primary key |
| 26 | On a primary lease the lessor credit is Platform revenue and the take is 0 | Book it as take | One shape for every lease (charge = lessor credit + take); the take measures only the re-leasing spread |
| 27 | When a renter ends a spot re-lease early, the owner still pays for the return scrub | Bill whoever caused it | One rule instead of per-cause billing; the owner prices it into the listing |
| 28 | Refunds are refund settlements with negative legs | A refund entry type with positive amounts | One balance rule for charges, refunds and reversals |
| 29 | Invoices link to entries through `invoice_line` | `invoice_id` on the ledger entry | Setting it after posting would update the append-only ledger (I9) |
| 30 | `offer_period` and `settled_period` | `window` and `interval` | Both are SQL keywords |

## Lake and warehouse

```mermaid
flowchart LR
    PG[(Postgres<br/>hot, constrained)] -- "CDC (logical replication)" --> RAW[S3 raw/<br/>change log, Parquet]
    PG -- "closed days<br/>(archive job)" --> ARC[S3 archive/<br/>inference events]
    RAW --> STG[Redshift staging<br/>+ SCD2 history]
    ARC -- COPY --> STG
    STG --> MART[Marts<br/>facts + dimensions]
    MART --> ECON[Economics view]
```

| Store | Holds | Use it for | Don't use it for |
|---|---|---|---|
| **Postgres** | Current state and recent history; every write checked | Correct writes; who holds a server now; settling and invoicing | Long history, wide scans, finance reporting |
| **S3 lake** (Parquet, by date) | The change log of every table; archived inference days | Immutable history at any volume; replaying the warehouse; audit | Governed metrics |
| **Redshift** (dbt) | Modeled facts and dimensions | Metrics finance relies on; the economics view | Enforcing business rules: that happened upstream |

Data quality starts in Postgres, so the warehouse checks that its numbers match production instead of repairing data.

### Moving the data

| Pattern | Tables | How |
|---|---|---|
| Append-only, CDC | `hardware_event`, `settlement`, `ledger_entry`, `invoice_line` | Inserts only: a straight append |
| Mutable, CDC with history | `lease`, `listing`, `access_grant`, `party`, `invoice` | Every change lands with its commit time; staging keeps an SCD2 history, so a lease's path through its states is visible, not just its final state |
| Reference, CDC | `server`, `supply_contract`, `payment_instrument`, `allowed_transition`, `inference_price` | Current row is enough |
| Bulk, archive | `inference_event` | Not streamed. Closed days are exported to `archive/` as Parquet and dropped from Postgres; the warehouse loads them by COPY |

**CDC options considered.** AWS DMS from RDS to S3 was chosen: managed, writes Parquet with the operation and commit time, no Kafka. Not taken: Debezium to Kinesis and Firehose (three moving parts); Debezium with Kafka (Kafka with one reader); Redshift zero-ETL (log-based too, but it lands in Redshift with no lake, so nothing to replay from or archive to, and history mode isn't documented for RDS for PostgreSQL); a trigger-written change log (no commit time inside a trigger). The generator writes one statement per transaction, so no row changes twice under one commit time.

**SCD2** on `lease`, `listing`, `access_grant`, `party` (type and name only) and `invoice`. Each history model has `valid_from`, `valid_to` (null while current), `is_current` and the change operation; a delete closes the last version.

### Marts

Dimensions: `dim_party` (type and name; contact and KYC fields never leave Postgres), `dim_server`, `dim_lease`, `dim_date`, `dim_hour`. All UTC.

| Fact | Grain | Answers |
|---|---|---|
| `fct_server_hour` (the book) | server × hour | Minutes in each state over each contracted hour; billable minutes; idle vs working |
| `fct_ledger_entry` | ledger entry | Revenue, credits, take, refunds, supplier payments, by party, lease and period |
| `fct_lease` | lease (accumulating snapshot) | Handover time, end reason, minutes held, amounts billed |
| `fct_listing` | listing (accumulating snapshot) | Time to take, share of listed minutes rented, withdrawn and expired listings |
| `fct_inference_hour` | customer × server × model × hour | Requests, tokens, charge (unrounded) |
| `fct_amortized_cost` | server × day | The upfront payment spread over servers and term days |
| `fct_invoice` | invoice line | What was billed, for B2 |

**The economics view** (`economics_server_month`), one row per server per month: contracted minutes, utilization (billable ÷ contracted), primary revenue, re-leasing take, inference take, refunds (the Platform's own legs), amortized cost, and margin. It answers how much the Platform earns from capacity owners would otherwise leave idle, and from capacity nobody leases.

A failed check should stop a mart from publishing, so finance sees yesterday's correct number instead of today's wrong one. The prototype doesn't do this yet: `dbt build` stops what depends on a failed check but leaves that table visible. Publishing needs a build schema swapped in only after every check passes.

### Warehouse decisions and paths not taken

| # | Decision | Alternative not taken | Why |
|---|---|---|---|
| 1 | CDC from the database log | Nightly dumps, or polling `updated_at` | Polling sees only a lease's latest state, not each step; the log gives every change's commit time |
| 2 | DMS to S3 first; Kafka when a real-time consumer exists | Kafka from day one | With one reader, Kafka adds operations without a consumer |
| 3 | The book at server-hour grain, minutes as measures | Minute grain | Billing precision stays in Postgres. A 1,000-server fleet at minute grain is 525 million rows a year for no extra answer |
| 4 | The ledger fact at entry grain | Settlement grain | Reversals and refunds stay visible; totals are a `group by` |
| 5 | Accumulating snapshots for leases and listings, plus SCD2 history | SCD2 only | Durations become single-row measures |
| 6 | Raw inference events in the lake; hourly aggregates in Redshift | All raw events in Redshift | Volume grows fastest here, and finance needs hourly totals |
| 7 | Plain Parquet, partitioned by date | Apache Iceberg | The lake is append-only. Move to Iceberg when it needs updates, deletes (retention requests) or time travel |
| 8 | Contact and KYC fields stay in Postgres | Copy them to the warehouse | No metric needs them; personal data stays in one place |
| 9 | Transformations as dbt models with tests | Stored procedures or views | Reviewed and tested, with the checks next to the models they check |

## Inference, volume and the archive

Inference is the second product: an append-only event per request (customer, server, model, input and output tokens, latency), billed per token through the same ledger, one settlement per customer and UTC day. Traffic is synthetic, shaped by the trace's hourly genai and embedding requests: about three million events in a week, one Postgres partition per UTC day, loaded before CDC started and excluded from it.

The archive job ([`src/gpu_data/archive.py`](../../src/gpu_data/archive.py)) moves closed days to the lake:

```
per closed day, older than the hot window:
  psql \copy partition → CSV → DuckDB → Parquet ── verify rows, token sums, first and last event ──> S3
  archive_inference_day(): totals match, customer-days settled, default partition empty
    → manifest row → DETACH → DROP     (one transaction; if any check fails, nothing changes)
```

Python exports and uploads, but Postgres decides whether a partition may go, so a bug in the job fails loudly instead of losing a day.

### Archive decisions and paths not taken

| # | Decision | Alternative | Why |
|---|---|---|---|
| 1 | Measure at 3M events (~430K a day); go bigger only if the plans don't separate | Start larger | 3M rows (~0.5 GB) already exceed `shared_buffers` (128 MB) |
| 2 | Baseline: a flat copy with the same primary key, loaded in key order and analyzed | A flat copy with no index | A fair baseline has the same time-leading index; a strawman would flatter partitioning |
| 3 | EXPLAIN (ANALYZE, BUFFERS), warm cache, median of 5. Retention: clock time, WAL bytes, table size, and the VACUUM a DELETE then needs | Single runs, cold cache | Buffers are the stable number on a laptop; timings are labelled local |
| 4 | Export with psql `\copy` → CSV → DuckDB → Parquet (zstd) → S3 | The RDS `aws_s3` extension (CSV only, RDS only); snapshot export (whole snapshot, not per partition) | Runs locally and on RDS unchanged; typed Parquet; the file is verified before anything is dropped |
| 5 | `archive/inference_event/day=YYYY-MM-DD/part-0.parquet`, outside `raw/` | Under `raw/` | `raw/` is the change log and reloads whole; Hive-style folders let Athena or Spectrum read the archive later. A rerun overwrites `part-0`; bucket versioning keeps the old object |
| 6 | The drop is guarded by `archive_inference_day()` in plpgsql, with an append-only manifest | All checks in Python | Rules that protect data live in Postgres; the manifest is the audit trail of what left, when, where to and its totals |
| 7 | A 2-day hot window against an `--as-of` date | Archive everything at once | The week is synthetic, so "now" is a parameter; two runs show hot and archived days side by side |
| 8 | Plain `DETACH PARTITION`, then `DROP` | `DETACH ... CONCURRENTLY` | Not allowed while a default partition exists, and not inside a transaction block; plain DETACH is a brief catalog lock at this size |
| 9 | Strays stop the job (checks A1, A2) | Move them automatically | A stray means a clock or partition bug; it should be explained, not tidied away |
| 10 | The warehouse loads the archive by COPY | Spectrum or Athena over it | 3M rows copy in seconds with the same macro as the change log. Spectrum is the path once the archive outgrows the warehouse |
| 11 | Inference prices come from `inference_price` through CDC | Prices hard-coded in dbt | The warehouse charge must use the same prices as `settle_inference()` |
| 12 | `fct_inference_hour` carries the unrounded charge (tokens × price ÷ 1M); per customer-day, `round(sum(charge), 4)` equals the ledger exactly; per month, the server totals are within 0.00005 per customer-day | Allocate each ledger amount to servers pro rata | Same formula as Postgres, so the customer-day match is exact with no allocation code; the only difference left is sub-cent rounding, and the test states its bound |
| 13 | The demo replays story 2 on a fresh database, one write and the query that shows it per step, ending with a check against [`stories.md`](stories.md) | Read-only queries over the finished week | Writes accepted live make the point that reading a finished week can't |
| 14 | Integrity, live: six bad writes against the demo's state, each printing its `ERROR` | Run the 26-check test suite live | Six real error messages read better than a pass count; the suite stays the full test |

## The real data

The backdrop is one week of the public [Alibaba GPU cluster trace](https://github.com/alibaba/clusterdata) (`cluster-trace-gpu-v2026`): trace days 109–115, shown as Monday 20 April to Sunday 26 April 2026. Day 109 is a Monday by the trace's weekly cycle (daily GPU-pod arrivals, detrended against a centred 7-day mean and averaged by `day % 7`, dip on two consecutive days). Network data exists only for this week.

### Server selection

[`sql/select_servers.sql`](../../sql/select_servers.sql), against the DuckDB views in [`sql/views.sql`](../../sql/views.sql):

1. **Pool:** A100, 8 GPUs, present all 168 hours, one cluster: 525 servers.
2. **Hourly occupancy:** `least(sum(used_gpu_hours), gpu_count) / gpu_count`, rounded to 6 decimals before capping; hours with no pods count as 0.
3. **Label:** idle < 0.1, busy > 0.9, otherwise mid.
4. **Group** (first match): shift (busy ≥ 0.8 on days 109–111 and idle ≥ 0.6 on days 113–115), mostly busy (busy ≥ 0.8), mostly idle (idle ≥ 0.8), mixed (idle ≥ 0.2), other.
5. **Pick:** fewest label switches, ties by `server_id`: 1 shift, 3 mostly busy, 2 mostly idle, 4 mixed.

Rounding to 6 decimals matters: DuckDB sums in parallel, so an exact float comparison changes from run to run. Reruns give the same 10 servers. They are named S1–S10 in [`sql/seed/servers.sql`](../../sql/seed/servers.sql); [`stories.md`](stories.md) says which story uses which.

### Data quality

| # | Check | Result (days 109–115) |
|---|---|---|
| DQ1 | One row per pod × server × hour | Passes: 0 duplicates |
| DQ2 | Per server-hour, summed `used_gpu_hours` ≤ `gpu_count` | Fails on 5.8% of GPU server-hours (311,024 of 5.33M); 17 of the 1,680 selected server-hours |

DQ2's excess is about 1% of usage. Duplicates are ruled out (DQ1 passes); pods starting or ending in the hour explain at most 78% of the excess ([`sql/checks/dq2_overcap_handover.sql`](../../sql/checks/dq2_overcap_handover.sql)). The cause is unknown; the leading hypothesis is that `used_gpu_hours` records allocation and the scheduler over-allocates. **Handling:** usage is capped at `gpu_count` per server-hour and the raw value kept. Billing never reads usage; it reads leases.

## Designed, not built

- **Reverse ETL:** batch features from the warehouse (for example, per-server idle probability) written back to price listings.
- **Per-GPU tenancy:** GPU-level leases and scrubbing.
- **Pricing policy:** the price cap and spot below fixed, in the application layer.
- **A relisting fee:** a value-add lever on top of time-based billing.
- **Deeper re-leasing:** the lease points at its parent, so depth is a rule, not a redesign.

Known limits before production:

- The publish gate above.
- R1 compares against the lake's replica of the append-only ledger, not Postgres itself.
- A server added mid-term re-spreads amortized cost already reported.
- The DMS password is in Terraform state; it belongs in Secrets Manager.
- The lake allows `force_destroy`; RDS has no final snapshot or deletion protection.
- Archive lifecycle rules (Glacier, expiring old versions), restoring a day from Parquet, and scheduling the archive job are not built.
- Late events for an archived day land in the default partition and stop the job; re-exporting is manual.

## Directions

The marts answer utilization (`fct_server_hour`) and margin per GPU-hour (the economics view, `fct_amortized_cost`) today. The open question is whether re-leasing adds revenue or moves it: a renter on an owner's listing pays the Platform a 25% take, and the same renter on idle Platform capacity would pay it all.

Every GPU-hour goes to a direct lease, a re-lease or inference. Financial models weigh them:

- **Re-lease or lease direct:** for every re-leased hour, was Platform capacity idle that the renter could have taken at full price? That sets the price floor for re-listings.
- **Inference or lease:** an hour on inference earns its token take, a leased hour its price. Which wins, by server and hour of the week, and what a 30-minute recall costs.
- **Allocation:** the order demand fills direct leases, owners' listings and inference, measured as margin per GPU-hour against today's order.

A 90-day plan:

| Days | Deliver |
|---|---|
| 1–30 | Numbers Finance signs: utilization, margin per GPU-hour and take, defined with Finance. dbt governance: an owner and a contract on every mart, source freshness on the lake, `dbt build` in CI on every change |
| 31–60 | The first trade-off: a weekly fleet and margin review from the marts; re-lease against direct lease on live data; reconciliation checks (B2, R1) page whoever is on call |
| 61–90 | Price and retention: churn cohorts by first lease (this needs months of history); idle-probability pricing tested on part of the fleet; a cost review of the stack |
