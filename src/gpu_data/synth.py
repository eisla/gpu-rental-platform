"""The synthetic week: the scripted stories in docs/releasing-prototype/stories.md, emitted as SQL in
business-time order, one transaction per moment. Every row goes through the schema's constraints and
triggers, and the money through settle_lease() and refund_lease(), so a mistake here fails at load.

  uv run python -m gpu_data.synth cluster-trace-gpu-v2026/outputs/m5   # base.sql, week.sql, inference_event.csv
  psql -v ON_ERROR_STOP=1 -d <db> -f sql/schema.sql -f <out>/base.sql -f <out>/week.sql   # from the repo root
On RDS, start the DMS task between base.sql and week.sql, so the week's changes arrive as CDC.

The letters A-J name the servers (sql/seed/servers.sql); the SQL uses their trace ids.
"""
import csv
import random
import re
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SERVERS = dict(re.findall(r"\\set (S\d+) '(\w+)'", (REPO / "sql/seed/servers.sql").read_text()))
START = datetime(2026, 4, 20, tzinfo=timezone.utc)
END = START + timedelta(days=7)
DAY = timedelta(days=1)
FIXED, SPOT, TAKE = "0.05", "0.04", "0.25"   # Platform rates per minute; take on a re-lease
PLATFORM = "the Platform"
CUSTOMERS = ["Owner K", "Owner L", "Owner M", "Owner O", "Renter R", "Owner P", "Renter S", "Owner Q",
             "Owner U", "Owner V", "Renter W", "Spot Renter T", "Spot Renter Y"]
INFERENCE = ["Inference customer 1", "Inference customer 2"]
TRACE = REPO / "cluster-trace-gpu-v2026/outputs/inference_pods_hour.csv"
DAY0 = datetime(2026, 1, 1, tzinfo=timezone.utc)   # trace day 0
EVENTS = 3_000_000                                  # the week's inference events at scale 1
E_RECALLED = datetime(2026, 4, 23, 23, tzinfo=timezone.utc)   # S5's last full hour of capacity starts before this


def t(s):
    return datetime.fromisoformat("2026-" + s).replace(tzinfo=timezone.utc)


def ts(d):
    return f"{d:%Y-%m-%d %H:%M:%S}+00"


def lit(v):
    if v is None:
        return "null"
    if isinstance(v, datetime):
        return f"'{ts(v)}'"
    if isinstance(v, str):
        return "'" + v.replace("'", "''") + "'"
    return str(v)


def rng(a, b):
    return f"'[{ts(a)}, {ts(b)})'"


class Week:
    def __init__(self, seed, scale):
        self.seed, self.scale = seed, scale
        self.leases, self.listings, self.hardware_events = [], [], []
        self.party = {PLATFORM: 1, "Supplier A": 2} | {n: i for i, n in enumerate(CUSTOMERS + INFERENCE, 3)}
        self.card = {n: i for i, n in enumerate(CUSTOMERS, 1)}   # each customer's current instrument
        self.state = {}       # server -> hardware state
        self.grant_of = {}    # lease id -> its open access grant
        self.steps = []       # (when, n, statements)
        self.n_event = self.n_grant = 0
        self.inference_per_hour = {}   # (hour, model) -> events, planned from the trace

    def at(self, when, *stmts):
        self.steps.append((when, len(self.steps), stmts))

    # Hardware ---------------------------------------------------------------------------------
    def hw(self, server, when, to, reason):
        self.n_event += 1
        self.at(when, "insert into hardware_event (event_id, server_id, event_ts, from_state, to_state, reason) "
                f"overriding system value values ({self.n_event}, {lit(SERVERS[server])}, {lit(when)}, "
                f"{lit(self.state.get(server, 'none'))}, {lit(to)}, {lit(reason)});")
        self.state[server] = to
        self.hardware_events.append({"server_id": server, "ts": when, "to_state": to})
        return self.n_event

    def scrub(self, server, a, b):
        self.hw(server, a, "scrubbing", "tenant_change")
        return self.hw(server, b, "in_service", "scrub_ok")

    # Listings ---------------------------------------------------------------------------------
    def listing(self, when, server, holder, a, b, kind="fixed", price=FIXED, holder_lease=None, expires=None):
        lid = len(self.listings) + 1
        self.at(when, "insert into listing (listing_id, server_id, holder_id, holder_lease_id, offer_period, "
                "lease_type, price_per_min, expires_at) overriding system value values "
                f"({lid}, {lit(SERVERS[server])}, {self.party[holder]}, {lit(holder_lease)}, {rng(a, b)}, "
                f"{lit(kind)}, {price}, {lit(expires)});")
        self.listings.append({"server_id": server, "holder": holder, "start": a, "end": b, "status": "open"})
        return lid

    def listing_status(self, when, lid, status):
        self.at(when, f"update listing set status = {lit(status)} where listing_id = {lid};")
        self.listings[lid - 1]["status"] = status

    # Leases -----------------------------------------------------------------------------------
    def lease(self, when, server, lessee, a, b, kind="fixed", price=FIXED, listing=None, parent=None):
        lid = len(self.leases) + 1
        lessor = self.leases[parent - 1]["lessee"] if parent else PLATFORM
        card = self.card.get(lessee)   # the Platform's capacity lease needs none
        self.at(when, "insert into lease (lease_id, server_id, lessor_id, lessee_id, parent_lease_id, listing_id, "
                "payment_instrument_id, level, lease_type, period, price_per_min, take_rate) overriding system value "
                f"values ({lid}, {lit(SERVERS[server])}, {self.party[lessor]}, {self.party[lessee]}, {lit(parent)}, "
                f"{lit(listing)}, {lit(card)}, {2 if parent else 1}, {lit(kind)}, {rng(a, b)}, {price}, "
                f"{TAKE if parent else 0});")
        if listing:
            self.listings[listing - 1]["status"] = "taken"   # by the lease_takes_listing trigger
        self.leases.append({"server_id": server, "lessee": lessee, "level": 2 if parent else 1, "lease_type": kind,
                            "price": price, "start": a, "end": b, "status": "pending_handover",
                            "end_reason": None, "recall_notice_at": None})
        return lid

    def platform_lease(self, when, server, lessee, a=START, b=END, kind="fixed", price=FIXED):
        return self.lease(when, server, lessee, a, b, kind, price, listing=self.listing(when, server, PLATFORM, a, b, kind, price))

    def capacity(self, when, server):
        lid = self.lease(when, server, PLATFORM, START, END, "spot", 0)
        self.activate(START, lid)
        return lid

    def activate(self, when, lid):
        l = self.leases[lid - 1]
        self.at(when, f"update lease set status = 'active' where lease_id = {lid};")
        l["status"] = "active"
        if l["lease_type"] == "fixed":   # charged per UTC day, in advance; refunds follow maintenance
            day = l["start"].replace(hour=0, minute=0)
            while day < l["end"]:
                self.at(max(day, when), f"select settle_lease({lid}, {rng(day, day + DAY)});")
                day += DAY

    def grant(self, when, lid, scrub=None):
        self.n_grant += 1
        self.at(when, "insert into access_grant (grant_id, lease_id, server_id, scrub_event_id, granted_at) "
                f"overriding system value values ({self.n_grant}, {lid}, "
                f"{lit(SERVERS[self.leases[lid - 1]['server_id']])}, {lit(scrub)}, {lit(when)});")
        self.grant_of[lid] = self.n_grant
        if self.leases[lid - 1]["status"] == "pending_handover":
            self.activate(when, lid)

    def revoke(self, when, lid):
        self.at(when, f"update access_grant set revoked_at = {lit(when)} where grant_id = {self.grant_of.pop(lid)};")

    def handover(self, a, b, server, to_lease, from_lease=None):
        if from_lease:
            self.revoke(a, from_lease)
        self.grant(b, to_lease, scrub=self.scrub(server, a, b))

    def shorten(self, when, lid, end, notice=False):
        l = self.leases[lid - 1]
        self.at(when, f"update lease set period = tstzrange(lower(period), {lit(end)})"
                + (f", recall_notice_at = {lit(when)}" if notice else "") + f" where lease_id = {lid};")
        l["end"] = end
        if notice:
            l["recall_notice_at"] = when

    def end(self, when, lid, reason):
        l = self.leases[lid - 1]
        if lid in self.grant_of:
            self.revoke(when, lid)
        self.at(when, f"update lease set status = 'ended', end_reason = {lit(reason)} where lease_id = {lid};")
        l["status"], l["end_reason"] = "ended", reason
        if l["lease_type"] == "spot" and l["price"] != 0:   # spot is charged once, in arrears
            self.at(when, f"select settle_lease({lid}, {rng(l['start'], l['end'])});")

    def cancel(self, when, lid):
        self.at(when, f"update lease set status = 'cancelled' where lease_id = {lid};")
        self.leases[lid - 1]["status"] = "cancelled"

    def refund(self, when, lid, a, b):
        self.at(when, f"select refund_lease({lid}, {rng(a, b)});")

    # Output -----------------------------------------------------------------------------------
    def write_csv(self, f):
        rnd = random.Random(self.seed)
        out = csv.writer(f)
        for (hour, model), n in sorted(self.inference_per_hour.items()):
            servers = ["S4", "S5"] if hour < E_RECALLED else ["S4"]   # inside a capacity lease (I14)
            for _ in range(n):
                if model == "genai":
                    tin, tout = int(rnd.expovariate(1 / 800)), int(rnd.expovariate(1 / 250))
                    ms = 150 + tout * rnd.randint(10, 30)
                else:
                    tin, tout, ms = int(rnd.expovariate(1 / 200)), 0, rnd.randint(5, 50)
                out.writerow((ts(hour + timedelta(seconds=rnd.randrange(3600))), SERVERS[rnd.choice(servers)],
                              self.party[rnd.choice(INFERENCE)], model, tin, tout, ms))

    def sql(self):
        return self.base_sql() + "\n" + self.week_sql()

    # Part 1, before the DMS task starts: reference rows, the trace and the inference events. DMS copies
    # it as its full load, and inference (excluded from CDC) never holds WAL behind a replication slot.
    def base_sql(self, csv_path="cluster-trace-gpu-v2026/outputs/m5/inference_event.csv"):
        parties = ",\n    ".join(f"({i}, {lit('platform' if i == 1 else 'supplier' if i == 2 else 'customer')}, {lit(n)})"
                                 for n, i in self.party.items())
        cards = ",\n    ".join(f"({i}, {self.party[n]}, '2026-01-01')" for i, n in enumerate(CUSTOMERS, 1))
        servers = ",\n    ".join(f"({lit(s)}, 1, 'c1', 'A100', 8, '2026-04-02')" for s in SERVERS.values())
        return f"""-- Generated by gpu_data.synth (seed {self.seed}); do not edit. Part 1: load after sql/schema.sql, from the repo root.
\\set ON_ERROR_STOP on
set client_min_messages = warning;
\\o /dev/null

begin;
insert into party (party_id, party_type, name) overriding system value values
    {parties};
insert into payment_instrument (instrument_id, party_id, valid_from) overriding system value values
    {cards};
insert into supply_contract (contract_id, supplier_id, term, upfront_amount) overriding system value values
    (1, 2, '[2026-01-01, 2027-01-01)', 1000000);
insert into server (server_id, contract_id, cluster_id, gpu_spec, gpu_count, available_from) values
    {servers};
with s as (insert into settlement (settlement_type, contract_id, settled_period)
           values ('supply', 1, '[2026-01-01, 2027-01-01)') returning settlement_id)
insert into ledger_entry (settlement_id, party_id, entry_type, amount)
select settlement_id, p, 'supply_payment', a from s, (values (2, 1000000), (1, -1000000)) v(p, a);
insert into inference_price (model, input_per_mtok, output_per_mtok) values ('genai', 0.50, 1.50), ('embedding', 0.10, 0);
commit;

\\copy usage_hour from 'cluster-trace-gpu-v2026/outputs/select_servers.csv' with (format csv, header true)
select create_inference_partitions('2026-04-20', '2026-04-27');
\\copy inference_event (event_ts, server_id, customer_id, model, input_tokens, output_tokens, latency_ms) from '{csv_path}' with (format csv)
"""

    # Part 2, once the DMS task is in CDC: the week's changes in business-time order, one statement per
    # transaction, so no row changes twice under one commit time (the SCD2 order relies on it).
    def week_sql(self):
        out = [f"""-- Generated by gpu_data.synth (seed {self.seed}); do not edit. Part 2: load after base.sql.
\\set ON_ERROR_STOP on
set client_min_messages = warning;
\\o /dev/null
"""]
        for when, _, stmts in sorted(self.steps):
            out.append(f"-- {ts(when)}\nbegin;\n" + "\n".join(stmts) + "\ncommit;\n")
        out.append("""-- April invoices: drafted at 0 with each customer's charge entries, then finalized to the sum of the lines (B2)
begin;
insert into invoice (party_id, payment_instrument_id, billing_month, total)
select e.party_id, (select max(instrument_id) from payment_instrument i where i.party_id = e.party_id and i.valid_to is null),
       '[2026-04-01, 2026-05-01)', 0
from ledger_entry e join party p using (party_id)
where e.entry_type = 'charge' and p.party_type = 'customer'
group by e.party_id;
insert into invoice_line (invoice_id, entry_id)
select i.invoice_id, e.entry_id from invoice i join ledger_entry e on e.party_id = i.party_id and e.entry_type = 'charge';
commit;

begin;
update invoice i set total = s.total
from (select l.invoice_id, sum(e.amount) as total from invoice_line l join ledger_entry e using (entry_id) group by 1) s
where i.invoice_id = s.invoice_id;
commit;

-- Move each identity sequence past the explicit ids above
select setval(pg_get_serial_sequence(table_name, column_name), 1000, false)
from information_schema.columns where table_schema = 'public' and is_identity = 'YES'
  and table_name in ('party', 'payment_instrument', 'supply_contract', 'listing', 'lease', 'access_grant', 'hardware_event');
""")
        return "\n".join(out)


def stories(w):
    taken = t("04-19 12:00")   # the week's primary leases are taken the day before

    for server in SERVERS:      # delivered and brought up before the week
        w.hw(server, t("04-01 00:00"), "initializing", "delivered")
        w.hw(server, t("04-02 00:00"), "in_service", "bring_up_ok")

    # Background: steady owners all week
    for server, owner in zip(["S1", "S2", "S3"], ["Owner K", "Owner L", "Owner M"]):
        w.grant(START, w.platform_lease(taken, server, owner))

    # Story 1 (S8): Owner O re-leases idle time to Renter R
    o = w.platform_lease(taken, "S8", "Owner O")
    w.grant(START, o)
    lst = w.listing(t("04-22 21:00"), "S8", "Owner O", t("04-23 00:00"), END, holder_lease=o)
    r = w.lease(t("04-22 22:00"), "S8", "Renter R", t("04-23 00:30"), t("04-26 12:00"), listing=lst, parent=o)
    w.handover(t("04-23 00:00"), t("04-23 00:30"), "S8", r, from_lease=o)
    w.at(t("04-24 00:00"), f"update party set name = 'R Labs' where party_id = {w.party['Renter R']};")
    w.end(t("04-26 12:00"), r, "term_end")
    w.handover(t("04-26 12:00"), t("04-26 12:30"), "S8", o)

    # Story 2 (S6): maintenance during Renter S's re-lease of Owner P's server
    p = w.platform_lease(taken, "S6", "Owner P")
    w.grant(START, p)
    lst = w.listing(t("04-21 15:00"), "S6", "Owner P", t("04-22 00:00"), END, holder_lease=p)
    s = w.lease(t("04-21 18:00"), "S6", "Renter S", t("04-22 00:30"), t("04-26 00:00"), listing=lst, parent=p)
    w.handover(t("04-22 00:00"), t("04-22 00:30"), "S6", s, from_lease=p)
    new_card = len(w.card) + 1   # Owner P replaces a card
    w.at(t("04-23 00:00"),
         f"insert into payment_instrument (instrument_id, party_id, valid_from) overriding system value values "
         f"({new_card}, {w.party['Owner P']}, '{ts(t('04-23 00:00'))}');")
    w.at(t("04-23 00:00"),
         f"update payment_instrument set valid_to = '{ts(t('04-23 00:00'))}' where instrument_id = {w.card['Owner P']};")
    w.card["Owner P"] = new_card
    w.hw("S6", t("04-24 08:00"), "maintenance", "unplanned")
    w.hw("S6", t("04-24 14:00"), "in_service", "repaired")
    for lid in (s, p):
        w.refund(t("04-24 15:00"), lid, t("04-24 08:00"), t("04-24 14:00"))
    w.end(t("04-26 00:00"), s, "term_end")
    w.handover(t("04-26 00:00"), t("04-26 00:30"), "S6", p)

    # Story 3 (S4, S5): Platform capacity; S5 recalled for Owner Q with 30 minutes' notice
    w.capacity(taken, "S4")
    e = w.capacity(taken, "S5")
    lst = w.listing(t("04-23 23:00"), "S5", PLATFORM, t("04-24 00:00"), END)
    w.shorten(t("04-23 23:00"), e, t("04-23 23:30"), notice=True)
    q = w.lease(t("04-23 23:00"), "S5", "Owner Q", t("04-24 00:00"), END, listing=lst)
    w.end(t("04-23 23:30"), e, "lessor_recalled")
    w.handover(t("04-23 23:30"), t("04-24 00:00"), "S5", q)

    # Appendix (S7): Owner V's withdrawn listing, then Renter W's cancelled handover
    v = w.platform_lease(taken, "S7", "Owner V")
    w.grant(START, v)
    lst = w.listing(t("04-20 09:00"), "S7", "Owner V", t("04-20 12:00"), t("04-23 00:00"), holder_lease=v)
    w.listing_status(t("04-21 10:00"), lst, "withdrawn")
    lst = w.listing(t("04-24 09:00"), "S7", "Owner V", t("04-25 00:00"), END, holder_lease=v)
    wl = w.lease(t("04-24 10:00"), "S7", "Renter W", t("04-25 00:30"), END, listing=lst, parent=v)
    w.revoke(t("04-25 00:00"), v)
    w.hw("S7", t("04-25 00:00"), "scrubbing", "tenant_change")
    w.hw("S7", t("04-25 00:30"), "maintenance", "scrub_failed")
    w.cancel(t("04-25 00:30"), wl)
    w.hw("S7", t("04-25 06:00"), "in_service", "repaired")
    w.refund(t("04-25 06:00"), v, t("04-25 00:30"), t("04-25 06:00"))
    # the scrub starts a minute after the repair: a server's events need distinct, whole-minute times
    w.grant(t("04-25 06:30"), v, scrub=w.scrub("S7", t("04-25 06:01"), t("04-25 06:30")))

    # Appendix (S9): Spot Renter T recalled for Owner U
    tl = w.platform_lease(taken, "S9", "Spot Renter T", kind="spot", price=SPOT)
    w.grant(START, tl)
    lst = w.listing(t("04-23 11:00"), "S9", PLATFORM, t("04-23 12:00"), END)
    w.shorten(t("04-23 11:00"), tl, t("04-23 11:30"), notice=True)
    u = w.lease(t("04-23 11:00"), "S9", "Owner U", t("04-23 12:00"), END, listing=lst)
    w.end(t("04-23 11:30"), tl, "lessor_recalled")
    w.handover(t("04-23 11:30"), t("04-23 12:00"), "S9", u)

    # Appendix (S10): an expired listing; Spot Renter Y ends early
    lst = w.listing(taken, "S10", PLATFORM, START, t("04-22 00:00"), expires=t("04-20 12:00"))
    w.listing_status(t("04-20 12:00"), lst, "expired")
    y = w.platform_lease(t("04-21 12:00"), "S10", "Spot Renter Y", t("04-22 08:00"), END, "spot", SPOT)
    w.grant(t("04-22 08:00"), y)
    w.shorten(t("04-24 20:00"), y, t("04-24 20:00"))
    w.end(t("04-24 20:00"), y, "lessee_terminated")

    # Week end: what is still running ends at its term, re-leases before their parents
    for lid, l in sorted(enumerate(w.leases, 1), key=lambda x: -x[1]["level"]):
        if l["status"] == "active" and l["end"] == END:
            w.end(END, lid, "term_end")


def inference(w):
    rows = list(csv.DictReader(TRACE.open()))
    k = EVENTS * w.scale / sum(int(r["pods"]) for r in rows)
    for r in rows:
        hour = DAY0 + timedelta(days=int(r["day"]), hours=int(r["hour"]))
        w.inference_per_hour[hour, r["model"]] = round(int(r["pods"]) * k)
    day = START
    while day < END:   # one settlement per customer and day, once the day is over
        for c in INFERENCE:
            w.at(day + DAY, f"select settle_inference({w.party[c]}, {rng(day, day + DAY)});")
        day += DAY


def generate(seed, scale=1.0):
    w = Week(seed, scale)
    stories(w)
    inference(w)
    return w


if __name__ == "__main__":
    out = Path(sys.argv[1] if len(sys.argv) > 1 else "cluster-trace-gpu-v2026/outputs/m5")
    out.mkdir(parents=True, exist_ok=True)
    week = generate(seed=7)
    (out / "base.sql").write_text(week.base_sql(out / "inference_event.csv"))
    (out / "week.sql").write_text(week.week_sql())
    with (out / "inference_event.csv").open("w", newline="") as f:
        week.write_csv(f)
    print(out)
