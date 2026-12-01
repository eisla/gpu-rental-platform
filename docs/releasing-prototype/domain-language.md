# Domain Language: Re-leasing Prototype

"Platform" is the GPU reseller this prototype models. The design that uses these words: [`design.md`](design.md).

## Parties

| Term | Meaning |
|---|---|
| **Supplier** | Sells server capacity to the Platform under a supply contract, paid upfront |
| **Platform** | Buys capacity from suppliers and leases it to customers. The root holder of every server it has under contract |
| **Owner** | A customer holding a primary lease from the Platform |
| **Renter** | A customer holding a re-lease from an owner, through the Platform |
| **Customer** | Any owner or renter. Synthetic in the prototype |
| **Payment method** | A customer's means of paying; it must be valid for a lease to be created. Synthetic |
| **Lessor / lessee** | The giving and receiving side of any one lease. The Platform is lessor to the owner; the owner is lessor to the renter |
| **Holder** | Whoever has access to a server right now: the deepest active lease, or the Platform if none |

## Hardware (from the trace)

| Term | Meaning |
|---|---|
| **GPU** | One accelerator. Not individually identified in the trace |
| **Server** | One machine with a fixed GPU count. **The leasing unit** in the built version |
| **Cluster** | A pool of servers under one scheduler; may stand in for a supplier site |
| **Pod** | One running unit of work on one server; the source of real usage |
| **Workload** | A job made of one or more pods |

## Contracts and leases

| Term | Meaning |
|---|---|
| **Supply contract** | The Platform's right to one or more servers (a fleet) for a term. Its end automatically decommissions its servers, from any state |
| **Lease** | A right to a server for a period, granted by a lessor to a lessee. Primary leases and re-leases are the same concept; a re-lease points to its parent lease. One level of re-leasing in this prototype |
| **Fixed lease** | Runs to its end date. Neither side can end it early |
| **Spot lease** | The lessor can recall it with 30 minutes' notice, and the lessee can terminate it |
| **Term ceiling** | A lease can't end after its parent lease or the supply contract |
| **Listing** | A holder's offer of a server for a window: indefinite (up to the holder's lease end) or fixed (a start date and a duration). The holder can withdraw it or set an expiry |
| **Handover** | The Platform's tacit approval: revoke the old holder's access, scrub, grant the new holder's access |
| **Entitlement** | The commercial right a lease gives its lessee. Starts and ends with the lease |
| **Access grant** | The technical access (credentials) that enforces an entitlement. Issued only after a scrub, so it can start after the entitlement does |
| **Capacity lease** | The Platform's own spot lease on a server it uses for inference. Lessor and lessee are both the Platform; recalled when an owner wants the server. Its minutes count as used in the book (primary, billable); price 0, so its revenue is the inference take, which reaches the economics view with R3 |
| **Billable minutes** | Lease minutes minus out-of-service minutes |
| **Out-of-service minutes** | Minutes in any hardware state but in service or scrubbing: maintenance (planned or unplanned), initializing, decommissioned, and time before delivery |

## State layers

| Layer | States / events |
|---|---|
| **Hardware lifecycle** | initializing, in service, scrubbing, maintenance, decommissioned (terminal). Stored as timestamped events |
| **Commercial** | Supply contracts, leases, listings, handovers. Owns access |
| **Activity** | Idle vs. working, from real pod usage |

## Rules

- A scrub is mandatory between tenants. No access grant to a new holder until a scrub completes after the previous holder's revoke.
- A failed init or a failed scrub sends the server to maintenance. Maintenance can lead to in service or, manually, to decommissioned.
- Unplanned maintenance is the Platform's risk: affected minutes aren't billable, and refunds are new ledger entries, never edits.
- Decommissioned is terminal. Bringing hardware back is a new contract with new IDs.
- Only a fixed lease can be re-leased. An owner on a spot lease can't re-lease.
- A listing states whether it offers a spot or a fixed lease. A listing covers N hours; the agreed lease may be M ≤ N, inside the listing window. Negotiating a shorter term happens in the front end, outside the model.
- Billing is per minute.
- Maintenance on a re-leased server: the renter is refunded for the lost time; the owner is refunded their own lease charge for the lost time but doesn't receive the re-lease credit they would have earned.
- A partly taken listing closes; the holder re-lists the remainder. A listing can be all-or-nothing, in which case the lease must cover the whole window.
- Contract end decommissions a server from any state. Manual decommission is only from maintenance; mid-lease it ends the lease and its re-lease with reason `decommissioned`.
- Planned maintenance can overlap a lease and isn't billable, the same as unplanned.
- A scrub inside a holder's active lease is billable to that holder: the relister pays for re-lease handovers, going in and coming back. Scrubs outside any lease are the Platform's cost.
- Inference runs only on Platform capacity, under a capacity lease.

## Money

| Term | Meaning |
|---|---|
| **Renter charge** | What the renter pays, per minute used. The owner sets the price in the listing, capped at the Platform's own rate |
| **Owner credit** | Paid only for minutes actually rented and billed to the renter, never for listed-but-idle time |
| **Take** | The Platform's spread: renter charge − owner credit. Rate illustrative (~25%), stored on each lease. 0 on a primary lease, where the lessor credit is the Platform's revenue |
| **Settlement** | Per-minute precise; invoiced monthly, net of refunds |
| **Amortized cost** | The upfront supply payment spread over the contract term |

Pricing policies live in the application layer, not the database: the price cap (renter charge ≤ the Platform's rate) and spot priced below fixed. The model stores the prices; it doesn't check them.

## Inference volume and the archive

| Term | Meaning |
|---|---|
| **Inference event** | One request served on a server under a capacity lease: customer, model, input and output tokens. Millions of rows, kept in daily partitions |
| **Inference charge** | Tokens at the model's price per million, rounded to 4 places per customer-day; the Platform's take is the whole charge. One formula, `inference_charge()` |
| **Customer-day** | One inference customer on one UTC day: the unit inference is settled in. A customer-day whose charge rounds to 0 posts nothing |
| **Hot window** | The most recent days (2 by default) kept in Postgres; older days are closed |
| **Closed day** | A day older than the hot window: complete, settled, ready to archive |
| **Archive** | The lake's copy of closed days, one Parquet file per day. Once a day is archived and dropped, the archive is its only copy |
| **Manifest** | `inference_archive`: one append-only row per archived day, with the totals its export was verified against and its S3 key |
| **Stray** | An inference event outside every daily partition, caught by the default partition. A clock or partition bug; it stops archiving until explained (check A1). Check A2: no settled day is missing from both Postgres and the manifest |

## Commercial states

- **Listing:** open → taken | withdrawn | expired
- **Lease:** pending handover → active → ended, or pending handover → cancelled when the handover fails. End reasons: term end, terminated by the lessee (spot), recalled by the lessor (spot, 30 minutes' notice), decommissioned (manual, mid-lease). Full rules: [`design.md`](design.md#state-and-money)
- Maintenance doesn't change lease state; the hardware layer marks the time as not billable.
- A recall notice is an event with an effective time, not a state.
