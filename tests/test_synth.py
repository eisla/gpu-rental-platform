"""
Tests for the synthetic week generator.
Run: uv run python -m unittest tests/test_synth.py
"""
import csv
import io
import statistics
import unittest
from collections import Counter, defaultdict
from datetime import datetime, timedelta, timezone
from pathlib import Path

from gpu_data.synth import generate

TRACE = Path(__file__).parent.parent / "cluster-trace-gpu-v2026/outputs/inference_pods_hour.csv"
DAY0 = datetime(2026, 1, 1, tzinfo=timezone.utc)  # trace day 0
SEED = 7


def t(s):
    return datetime.fromisoformat("2026-" + s).replace(tzinfo=timezone.utc)


if not TRACE.exists():
    raise unittest.SkipTest("needs the trace extracts: README, Run it")

WEEK = generate(seed=SEED)

# (server, lessee as first named, level, type, start, end): from stories.md
LEASES = [
    ("S1", "Owner K", 1, "fixed", "04-20 00:00", "04-27 00:00"),
    ("S2", "Owner L", 1, "fixed", "04-20 00:00", "04-27 00:00"),
    ("S3", "Owner M", 1, "fixed", "04-20 00:00", "04-27 00:00"),
    ("S4", "the Platform", 1, "spot", "04-20 00:00", "04-27 00:00"),
    ("S5", "the Platform", 1, "spot", "04-20 00:00", "04-23 23:30"),
    ("S5", "Owner Q", 1, "fixed", "04-24 00:00", "04-27 00:00"),
    ("S6", "Owner P", 1, "fixed", "04-20 00:00", "04-27 00:00"),
    ("S6", "Renter S", 2, "fixed", "04-22 00:30", "04-26 00:00"),
    ("S7", "Owner V", 1, "fixed", "04-20 00:00", "04-27 00:00"),
    ("S7", "Renter W", 2, "fixed", "04-25 00:30", "04-27 00:00"),
    ("S8", "Owner O", 1, "fixed", "04-20 00:00", "04-27 00:00"),
    ("S8", "Renter R", 2, "fixed", "04-23 00:30", "04-26 12:00"),
    ("S9", "Spot Renter T", 1, "spot", "04-20 00:00", "04-23 11:30"),
    ("S9", "Owner U", 1, "fixed", "04-23 12:00", "04-27 00:00"),
    ("S10", "Spot Renter Y", 1, "spot", "04-22 08:00", "04-24 20:00"),
]

# (server, lessee, status, end_reason, recall_notice_at)
ENDINGS = [
    ("S5", "the Platform", "ended", "lessor_recalled", "04-23 23:00"),
    ("S9", "Spot Renter T", "ended", "lessor_recalled", "04-23 11:00"),
    ("S10", "Spot Renter Y", "ended", "lessee_terminated", None),
    ("S7", "Renter W", "cancelled", None, None),
    ("S8", "Renter R", "ended", "term_end", None),
    ("S6", "Renter S", "ended", "term_end", None),
]

# (server, holder, start, end, status)
LISTINGS = [
    ("S8", "Owner O", "04-23 00:00", "04-27 00:00", "taken"),
    ("S6", "Owner P", "04-22 00:00", "04-27 00:00", "taken"),
    ("S7", "Owner V", "04-20 12:00", "04-23 00:00", "withdrawn"),
    ("S7", "Owner V", "04-25 00:00", "04-27 00:00", "taken"),
    ("S10", "the Platform", "04-20 00:00", "04-22 00:00", "expired"),
    ("S10", "the Platform", "04-22 08:00", "04-27 00:00", "taken"),
    ("S9", "the Platform", "04-20 00:00", "04-27 00:00", "taken"),
    ("S5", "the Platform", "04-24 00:00", "04-27 00:00", "taken"),
]

# (server, start, end): maintenance windows the refunds depend on
MAINTENANCE = [
    ("S6", "04-24 08:00", "04-24 14:00"),
    ("S7", "04-25 00:30", "04-25 06:00"),
]


class Deterministic(unittest.TestCase):
    def test_same_seed_same_output(self):
        a, b = generate(seed=SEED, scale=0.01), generate(seed=SEED, scale=0.01)
        self.assertEqual(a.sql(), b.sql())
        fa, fb = io.StringIO(), io.StringIO()
        a.write_csv(fa)
        b.write_csv(fb)
        self.assertEqual(fa.getvalue(), fb.getvalue())

    def test_other_seed_other_traffic(self):  # the commercial week is all scripted; the seed drives inference
        fa, fb = io.StringIO(), io.StringIO()
        generate(seed=SEED, scale=0.01).write_csv(fa)
        generate(seed=SEED + 1, scale=0.01).write_csv(fb)
        self.assertNotEqual(fa.getvalue(), fb.getvalue())


class Split(unittest.TestCase):
    def test_inference_loads_before_the_week(self):  # base.sql goes in before DMS starts, week.sql as CDC
        self.assertIn("copy inference_event", WEEK.base_sql())
        self.assertNotIn("inference_event", WEEK.week_sql())
        self.assertNotIn("insert into lease", WEEK.base_sql())

    def test_one_statement_per_transaction(self):  # no row changes twice under one commit time (SCD2 order)
        for tx in WEEK.week_sql().split("begin;")[1:]:
            body = tx.split("commit;")[0]
            if "invoice" not in body:  # the invoice draft inserts new rows into two tables
                self.assertEqual(body.count(";"), 1, body)


class Leases(unittest.TestCase):
    def test_no_overlap_per_server_and_level(self):  # I1, before Postgres sees it
        by_slot = defaultdict(list)
        for l in WEEK.leases:
            if l["status"] != "cancelled":
                by_slot[l["server_id"], l["level"]].append((l["start"], l["end"]))
        for slot, periods in by_slot.items():
            periods.sort()
            for (_, end), (start, _) in zip(periods, periods[1:]):
                self.assertLessEqual(end, start, slot)

    def test_scripted_leases(self):
        got = {(l["server_id"], l["lessee"], l["level"], l["lease_type"], l["start"], l["end"])
               for l in WEEK.leases}
        for s, who, level, kind, a, b in LEASES:
            with self.subTest(server=s, lessee=who):
                self.assertIn((s, who, level, kind, t(a), t(b)), got)

    def test_scripted_endings(self):
        got = {(l["server_id"], l["lessee"]): (l["status"], l["end_reason"], l["recall_notice_at"])
               for l in WEEK.leases}
        for s, who, status, reason, notice in ENDINGS:
            with self.subTest(server=s, lessee=who):
                self.assertEqual(got[s, who], (status, reason, notice and t(notice)))

    def test_scripted_listings(self):
        got = {(l["server_id"], l["holder"], l["start"], l["end"], l["status"]) for l in WEEK.listings}
        for s, who, a, b, status in LISTINGS:
            with self.subTest(server=s, holder=who, start=a):
                self.assertIn((s, who, t(a), t(b), status), got)

    def test_scripted_maintenance(self):
        events = sorted((e["server_id"], e["ts"], e["to_state"]) for e in WEEK.hardware_events)
        windows = {(s, a, b) for (s, a, st), (s2, b, _) in zip(events, events[1:])
                   if st == "maintenance" and s == s2}
        for s, a, b in MAINTENANCE:
            with self.subTest(server=s):
                self.assertIn((s, t(a), t(b)), windows)


@unittest.skipUnless(TRACE.exists(), "trace output not built")
class InferenceShape(unittest.TestCase):
    def setUp(self):
        self.pods = {}
        for line in TRACE.read_text().splitlines()[1:]:
            day, hour, model, pods = line.split(",")
            ts = DAY0 + timedelta(days=int(day), hours=int(hour))
            self.pods[ts, model] = int(pods)

    def test_about_three_million(self):
        self.assertTrue(2_500_000 <= sum(WEEK.inference_per_hour.values()) <= 3_500_000)

    def test_follows_trace_per_model(self):
        for model in ("genai", "embedding"):
            with self.subTest(model=model):
                keys = sorted(k for k in self.pods if k[1] == model)
                r = statistics.correlation([self.pods[k] for k in keys],
                                           [WEEK.inference_per_hour.get(k, 0) for k in keys])
                self.assertGreater(r, 0.95)

    def test_csv_rows_match_the_plan(self):
        w = generate(seed=SEED, scale=0.01)
        f = io.StringIO()
        w.write_csv(f)
        got = Counter()
        for row in csv.reader(io.StringIO(f.getvalue())):
            hour = datetime.fromisoformat(row[0].replace("+00", "+00:00")).replace(minute=0, second=0)
            got[hour, row[3]] += 1
        self.assertEqual(got, Counter({k: n for k, n in w.inference_per_hour.items() if n}))

    def test_no_events_outside_trace_hours(self):
        self.assertLessEqual(set(WEEK.inference_per_hour), set(self.pods))


if __name__ == "__main__":
    unittest.main()