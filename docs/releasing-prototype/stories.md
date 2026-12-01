# User Stories: Who Does What, When, and What It Costs

The scripted customers for the prototype's week (Mon 2026-04-20 to Mon 2026-04-27, trace days 109–115). The generator ([`src/gpu_data/synth.py`](../../src/gpu_data/synth.py)) reproduces these exactly; the settlement tests and [`sql/checks/story_amounts.sql`](../../sql/checks/story_amounts.sql) assert the amounts below, so every number on the slides is tested. Times are UTC; a period `[a, b)` includes `a` and excludes `b`. Amounts are in dollars at illustrative prices.

Why the model works this way: [`design.md`](design.md). Vocabulary: [`domain-language.md`](domain-language.md).

Servers are named S1–S10 (`sql/seed/servers.sql`); each story uses the server whose trace usage fits it. People keep letters: Owner P, Renter X. Renter X is `Renter S` in the data, the SQL demos and their transcripts; the docs call it X so it never reads as a server.

## Rules the amounts follow

| Rule | Value |
|---|---|
| Platform rate, fixed lease | 0.05 per minute |
| Platform rate, spot lease | 0.04 per minute |
| Re-lease price | 0.05 per minute (at the Platform's rate, the cap) |
| Take on a re-lease | 25% of the renter charge; 0 on a primary lease |
| Fixed leases | Charged daily in advance, per UTC day the lease covers. Maintenance found later is refunded as a new refund settlement, which is why story 2 has refunds to show |
| Spot leases | Charged in arrears, once, when the lease ends (it can be recalled or terminated at any time) |
| Billable minutes | Lease minutes minus maintenance minutes. A scrub inside a holder's lease is billable to that holder; a scrub outside any lease is the Platform's cost |
| Primary leases | Each customer's primary lease comes from a Platform listing (a lease needs a listing unless lessor = lessee) |
| Capacity leases | The Platform's own, price 0: they count in the book but post no settlement (a ledger amount can't be 0) |
| Inference price | Per million tokens: `genai` 0.50 input, 1.50 output; `embedding` 0.10 input. Charge = take, all to the Platform |

## Who is on which server

| Server | Trace usage | Who holds it | Story |
|---|---|---|---|
| S1, S2, S3 | Busy all week | Steady owners K, L, M, primary fixed lease all week | Background: the book's steady state |
| S4 | Idle all week | Platform capacity lease all week, inference | 3 |
| S5 | Idle all week | Platform capacity lease, recalled; then Owner Q | 3 |
| S6 | Busy to 04-21 13:00, then idle | Owner P, re-lease to Renter X | 2 |
| S7 | Idle, busy 04-23 11:00 to 04-24 21:00 | Owner V | Appendix: withdrawn listing, cancelled handover |
| S8 | Busy to 04-22 20:00, then idle (the shift server) | Owner O, re-lease to Renter R | 1 |
| S9 | Idle, busy from 04-23 12:00 | Spot Renter T, recalled; then Owner U | Appendix: spot recall |
| S10 | Mostly idle | Platform listings; Spot Renter Y | Appendix: expired listing, spot renter ends early |

## Story 1: the owner who rents out idle time (S8)

Owner O's workload stops on Wednesday evening. O lists the rest of the week; Renter R takes most of it; O pays for both scrubs and gets 75% of R's charge back as credit.

| When | What happens | Rows |
|---|---|---|
| 04-20 00:00 | O's primary fixed lease starts, `[04-20 00:00, 04-27 00:00)` at 0.05; access granted | lease, access_grant |
| 04-22 20:00 | O's workload ends (trace) | — |
| 04-22 21:00 | O lists `[04-23 00:00, 04-27 00:00)`, fixed, 0.05 | listing |
| 04-22 22:00 | R takes `[04-23 00:30, 04-26 12:00)`; listing taken | lease (level 2, take 0.25) |
| 04-23 00:00 | O's access revoked; scrub starts (tenant change) | access_grant, hardware_event |
| 04-23 00:30 | Scrub done; R's access granted; R's lease active | hardware_event, access_grant |
| 04-24 | R renames to "R Labs" (appendix: renamed customer) | party |
| 04-26 12:00 | R's lease ends at term; R's access revoked; scrub starts | lease, access_grant, hardware_event |
| 04-26 12:30 | Scrub done; O's access granted again | hardware_event, access_grant |

**Settlements**

| Lease | Day | Billable minutes | Charge | Lessor credit | Take |
|---|---|---|---|---|---|
| O (primary) | each of 04-20 … 04-26 | 1440 | 72.00 to O | 72.00 to the Platform | 0 |
| R (re-lease) | 04-23 | 1410 | 70.50 to R | 52.875 to O | 17.625 |
| R | 04-24 | 1440 | 72.00 | 54.00 | 18.00 |
| R | 04-25 | 1440 | 72.00 | 54.00 | 18.00 |
| R | 04-26 | 720 | 36.00 | 27.00 | 9.00 |

**Totals for the week:** O pays 504.00 and is credited 187.875, so O's idle time costs 316.125 instead of 504.00. R pays 250.50. The Platform earns 504.00 + 62.625 = 566.625 from S8, against 504.00 without re-leasing. The book shows 10,080 billable minutes on S8: the scrubs are inside O's lease.

## Story 2: maintenance during a re-lease (S6)

Owner P re-leases S6 to Renter X. Mid-lease, S6 goes into unplanned maintenance for six hours. X is refunded the lost minutes; P is refunded P's own charge for them but loses the credit X's minutes would have earned. The Platform carries the cost.

| When | What happens | Rows |
|---|---|---|
| 04-20 00:00 | P's primary fixed lease, `[04-20 00:00, 04-27 00:00)` at 0.05 | lease |
| 04-21 13:00 | P's workload ends (trace) | — |
| 04-21 15:00 | P lists `[04-22 00:00, 04-27 00:00)`, fixed, 0.05 | listing |
| 04-21 18:00 | X takes `[04-22 00:30, 04-26 00:00)` | lease (level 2) |
| 04-22 00:00–00:30 | Revoke P, scrub, grant X | access_grant, hardware_event |
| 04-23 | P replaces a card (appendix: replaced card) | payment_instrument |
| 04-24 08:00 | Unplanned maintenance starts | hardware_event |
| 04-24 14:00 | Repaired, back in service | hardware_event |
| 04-24 15:00 | Refund settlements for `[04-24 08:00, 04-24 14:00)` | settlement, ledger_entry |
| 04-26 00:00–00:30 | X's lease ends at term; revoke X, scrub, grant P | lease, access_grant, hardware_event |

**Settlements**

| Lease | Kind | Period | Minutes | Charge | Lessor credit | Take |
|---|---|---|---|---|---|---|
| P (primary) | charge | each day 04-20 … 04-26 | 1440 | 72.00 to P | 72.00 to the Platform | 0 |
| X (re-lease) | charge | 04-22 | 1410 | 70.50 to X | 52.875 to P | 17.625 |
| X | charge | 04-23, 04-24, 04-25 | 1440 each | 72.00 each | 54.00 each | 18.00 each |
| X | refund | `[04-24 08:00, 14:00)` | 360 | −18.00 to X | −13.50 to P | −4.50 |
| P | refund | `[04-24 08:00, 14:00)` | 360 | −18.00 to P | −18.00 to the Platform | 0 |

**Totals for the week:** X pays 286.50 − 18.00 = 268.50. P pays 504.00 − 18.00 = 486.00 and is credited 214.875 − 13.50 = 201.375. The Platform nets 486.00 + 71.625 − 4.50 = 553.125; the maintenance cost it 22.50. Every settlement, refunds included, balances: charge = credit + take (I10), and no refund exceeds the charge it reverses (I12). The book shows 360 out-of-service minutes on S6 on 04-24, so 9,720 billable minutes for the week.

## Story 3: inference fills the gaps (S4, S5)

Nobody leases S4 or S5, so the Platform runs inference on them under capacity leases. When Owner Q wants S5, the Platform recalls its own capacity lease with 30 minutes' notice.

| When | What happens | Rows |
|---|---|---|
| 04-20 00:00 | Capacity leases on S4 and S5, `[04-20 00:00, 04-27 00:00)`, spot, price 0, lessor = lessee = the Platform | lease |
| all week | Inference events on S4, and on S5 until 23:00 on 04-23 (the last full hour before the recall), shaped by the trace's hourly genai and embedding requests; two inference customers | inference_event (about 3 million rows, daily partitions) |
| 04-23 23:00 | Q takes a Platform listing on S5 for `[04-24 00:00, 04-27 00:00)`; recall notice on S5's capacity lease | listing, lease |
| 04-23 23:30 | Capacity lease on S5 ends (recalled); scrub starts (outside any lease, the Platform's cost) | lease, hardware_event |
| 04-24 00:00 | Scrub done; Q's access granted; Q's lease active | hardware_event, access_grant |
| each day | One inference settlement per customer and day: charge = tokens × price, take = charge | settlement, ledger_entry |

**Settlements**

| Lease or customer | Period | Charge | Lessor credit | Take |
|---|---|---|---|---|
| Capacity leases on S4 and S5 | — | none (price 0) | — | — |
| Q (primary) | 04-24, 04-25, 04-26 | 72.00 each to Q | 72.00 each to the Platform | 0 |
| Each inference customer | each day | Σ input tokens × input price + Σ output tokens × output price | — | = charge |

The inference totals depend on the generated volume, so the tests assert the rule, not a number: for every customer and day, the charge equals the token sum at the price table, and the take equals the charge. The slide shows the generated totals.

## Appendix stories

| Story | Server | What happens | Money |
|---|---|---|---|
| Spot renter recalled | S9 | T takes a Platform spot listing, `[04-20 00:00, 04-27 00:00)` at 0.04. U wants S9 from 04-23 12:00: recall notice 04-23 11:00, T's lease ends 11:30 (`lessor_recalled`); scrub 11:30–12:00 (the Platform's cost); U's fixed lease `[04-23 12:00, 04-27 00:00)` | T, in arrears: 5010 minutes, 200.40. U, in advance: 36.00 (04-23, 720 minutes) + 72.00 × 3 = 252.00 |
| Withdrawn listing | S7 | V lists `[04-20 12:00, 04-23 00:00)` on 04-20 09:00; nobody takes it; V withdraws it on 04-21 10:00 | None |
| Cancelled handover | S7 | V lists `[04-25 00:00, 04-27 00:00)`; W takes `[04-25 00:30, 04-27 00:00)`. The scrub at 04-25 00:00 fails at 00:30 and S7 goes to maintenance; W's lease is cancelled. Repaired 06:00; scrub 06:01–06:30 (hardware events are on whole minutes and can't share the repair's); V's access granted again | W pays nothing. V: 72.00 × 7 = 504.00, then a refund of 330 maintenance minutes (00:30–06:00) = −16.50, so 487.50 |
| Expired listing | S10 | The Platform lists `[04-20 00:00, 04-22 00:00)` with `expires_at` 04-20 12:00; nobody takes it | None |
| Spot renter ends early | S10 | Y takes a Platform spot listing, `[04-22 08:00, 04-27 00:00)` at 0.04, and terminates on 04-24 20:00 (`lessee_terminated`) | Y, in arrears: 3600 minutes, 144.00 |
| Renamed customer | — | Renter R becomes "R Labs" on 04-24 (party history: two versions) | None |
| Replaced card | — | Owner P's card ends 04-23; a new one starts 04-23 (reference data: current row only) | None; P's April invoice uses the new card |

## April invoices

One invoice per customer with charges, drafted with total 0 and then finalized to the sum of its lines. Expected totals (charge entries only, refunds included):

| Customer | Total |
|---|---|
| Owner O | 504.00 |
| Renter R ("R Labs") | 250.50 |
| Owner P | 486.00 |
| Renter X | 268.50 |
| Owner Q | 216.00 |
| Spot Renter T | 200.40 |
| Owner U | 252.00 |
| Owner V | 487.50 |
| Spot Renter Y | 144.00 |
| Steady owners K, L, M | 504.00 each |
| Inference customers | the generated daily charges summed |

Renter W has no invoice: a cancelled lease posts nothing.
