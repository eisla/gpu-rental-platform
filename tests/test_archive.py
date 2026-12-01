"""
Tests for the inference archive job: which days it archives, where they go in S3, and
that the CSV -> Parquet step keeps types, rows and token sums, so a bad file is caught before a drop.
Run: uv run python -m unittest tests/test_archive.py
"""
import tempfile
import unittest
from datetime import date, timedelta
from pathlib import Path

import duckdb

from gpu_data.archive import days_to_archive, s3_key, to_parquet, totals, verify

WEEK = [date(2026, 4, 20) + timedelta(days=i) for i in range(7)]   # 04-20 .. 04-26

# Postgres \copy ... (format csv, header) output for three events
CSV = """event_id,event_ts,server_id,customer_id,model,input_tokens,output_tokens,latency_ms
1,2026-04-21 00:00:00+00,s2,5,genai,1000,1000,10
2,2026-04-21 12:30:00.5+00,s2,6,genai,3000,500,20
3,2026-04-21 23:59:59.999999+00,s3,5,other,7,9,30
"""
EXPECTED = {"rows": 3, "input_tokens": 4007, "output_tokens": 1509,
            "min_ts_us": 1776729600000000, "max_ts_us": 1776815999999999}


class DaysToArchive(unittest.TestCase):
    def test_as_of_04_27_archives_five_and_keeps_two_hot(self):
        self.assertEqual(days_to_archive(WEEK, date(2026, 4, 27)), WEEK[:5])

    def test_as_of_04_29_archives_the_rest(self):
        self.assertEqual(days_to_archive(WEEK[5:], date(2026, 4, 29)), WEEK[5:])

    def test_boundary_day_stays_hot(self):
        # as of 04-27 with 2 hot days, 04-25 is the oldest hot day; 04-24 is the newest closed one
        self.assertEqual(days_to_archive([date(2026, 4, 24), date(2026, 4, 25)], date(2026, 4, 27)),
                         [date(2026, 4, 24)])

    def test_zero_hot_days_archives_everything_before_as_of(self):
        self.assertEqual(days_to_archive(WEEK, date(2026, 4, 26), hot_days=0), WEEK[:6])

    def test_refuses_a_day_already_archived_before_anything_is_uploaded(self):
        # 04-21 is in the manifest but has a partition again: re-exporting would overwrite its object
        with self.assertRaisesRegex(ValueError, "2026-04-21"):
            days_to_archive(WEEK, date(2026, 4, 27), archived=[date(2026, 4, 20), date(2026, 4, 21)])

    def test_archived_days_without_a_partition_are_fine(self):
        self.assertEqual(days_to_archive(WEEK[2:], date(2026, 4, 27), archived=WEEK[:2]), WEEK[2:5])

    def test_order_does_not_matter(self):
        self.assertEqual(days_to_archive(list(reversed(WEEK)), date(2026, 4, 27)), WEEK[:5])


class S3Key(unittest.TestCase):
    def test_hive_style_day_folder(self):
        self.assertEqual(s3_key(date(2026, 4, 21)), "archive/inference_event/day=2026-04-21/part-0.parquet")


class Parquet(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.csv = self.dir / "day.csv"
        self.csv.write_text(CSV)
        self.parquet = self.dir / "part-0.parquet"
        to_parquet(self.csv, self.parquet)

    def test_declared_types(self):
        types = {r[0]: r[1] for r in duckdb.sql(f"describe select * from '{self.parquet}'").fetchall()}
        self.assertEqual(types, {
            "event_id": "BIGINT", "event_ts": "TIMESTAMP WITH TIME ZONE", "server_id": "VARCHAR",
            "customer_id": "BIGINT", "model": "VARCHAR", "input_tokens": "INTEGER",
            "output_tokens": "INTEGER", "latency_ms": "INTEGER"})

    def test_round_trip_keeps_rows_sums_and_time_bounds(self):
        self.assertEqual(totals(self.parquet), EXPECTED)

    def test_verify_accepts_a_matching_file(self):
        verify(self.parquet, EXPECTED)

    def test_verify_rejects_a_changed_token_count(self):
        self.csv.write_text(CSV.replace(",7,9,", ",7,10,"))
        to_parquet(self.csv, self.parquet)
        with self.assertRaisesRegex(ValueError, "output_tokens"):
            verify(self.parquet, EXPECTED)

    def test_verify_rejects_a_missing_row(self):
        self.csv.write_text("\n".join(CSV.splitlines()[:3]) + "\n")   # header and the first two events
        to_parquet(self.csv, self.parquet)
        with self.assertRaisesRegex(ValueError, "rows"):
            verify(self.parquet, EXPECTED)

    def test_a_day_with_no_events_verifies_as_zeros(self):
        # what Postgres reports for an empty day: 0 rows, token sums 0 (coalesce), no first or last event
        self.csv.write_text(CSV.splitlines()[0] + "\n")
        to_parquet(self.csv, self.parquet)
        verify(self.parquet, {"rows": 0, "input_tokens": 0, "output_tokens": 0, "min_ts_us": None, "max_ts_us": None})

    def test_verify_rejects_shifted_time_bounds(self):
        # same rows and tokens, but the last event moved to the next day: what a time-zone slip looks like
        self.csv.write_text(CSV.replace("2026-04-21 23:59:59.999999+00", "2026-04-22 00:00:00+00"))
        to_parquet(self.csv, self.parquet)
        with self.assertRaisesRegex(ValueError, "max_ts_us"):
            verify(self.parquet, EXPECTED)


if __name__ == "__main__":
    unittest.main()
