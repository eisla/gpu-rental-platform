"""
Archive closed inference days from Postgres to the lake as Parquet, then drop their partitions (design.md, the archive).

  uv run python -m gpu_data.archive --as-of 2026-04-27 [--hot-days 2] [--dry-run] [--db gpu_m5_week]

For each day with a partition older than the hot window: \\copy the partition to CSV, convert to Parquet
with DuckDB, read the Parquet back and check rows, token sums and first and last event_ts against
Postgres, upload to s3://$LAKE_BUCKET/archive/inference_event/day=YYYY-MM-DD/part-0.parquet, check the
object's size (the content was verified locally, before the upload), then call archive_inference_day(), which re-checks the totals and settlements and alone
decides whether the partition is dropped. A crash between upload and drop leaves the day attached; the
rerun exports it again and overwrites the object (versioning keeps the old one).
--dry-run exports and verifies but neither uploads nor drops.

PSQL is the psql command (default: the local Docker container pg17).
"""
import argparse
import os
import shlex
import subprocess
import tempfile
from datetime import date, datetime, timedelta
from pathlib import Path

import duckdb

PSQL = shlex.split(os.environ.get("PSQL", "docker exec -i pg17 psql -U postgres"))
COLUMNS = {  # inference_event, in table order
    "event_id": "BIGINT", "event_ts": "TIMESTAMPTZ", "server_id": "VARCHAR", "customer_id": "BIGINT",
    "model": "VARCHAR", "input_tokens": "INTEGER", "output_tokens": "INTEGER", "latency_ms": "INTEGER",
}


def days_to_archive(partition_days, as_of, hot_days=2, archived=()):
    """The partition days older than the hot window: the last hot_days days before as_of stay.
    A day already in the manifest with a partition again (recreated, then late events) is refused here,
    before anything is uploaded: re-exporting it would overwrite the archived object. Manual, as part-1."""
    days = sorted(d for d in partition_days if d < as_of - timedelta(days=hot_days))
    again = [d for d in days if d in set(archived)]
    if again:
        raise ValueError(f"already archived but has a partition again: {', '.join(map(str, again))}; "
                         "late events need a manual part-1, not a re-export")
    return days


def s3_key(day):
    return f"archive/inference_event/day={day.isoformat()}/part-0.parquet"


def to_parquet(csv_path, parquet_path):
    cols = ", ".join(f"'{k}': '{v}'" for k, v in COLUMNS.items())
    duckdb.sql(f"copy (select * from read_csv('{csv_path}', header = true, columns = {{{cols}}})) "
               f"to '{parquet_path}' (format parquet, compression zstd)")


def totals(parquet_path):
    rows, inp, out, lo, hi = duckdb.sql(
        f"select count(*), coalesce(sum(input_tokens), 0), coalesce(sum(output_tokens), 0), "   # 0, not null, on an empty day, as in Postgres
        f"epoch_us(min(event_ts)), epoch_us(max(event_ts)) "
        f"from '{parquet_path}'").fetchall()[0]
    return {"rows": rows, "input_tokens": inp, "output_tokens": out, "min_ts_us": lo, "max_ts_us": hi}


def verify(parquet_path, expected):
    got = totals(parquet_path)
    wrong = [f"{k}: file {got[k]}, Postgres {expected[k]}" for k in expected if got[k] != expected[k]]
    if wrong:
        raise ValueError(f"{parquet_path} does not match Postgres: " + "; ".join(wrong))


def psql(db, sql, out=None):
    """Run sql through psql; return its unaligned output, or stream it to the open file out."""
    r = subprocess.run(PSQL + ["-X", "-q", "-At", "-v", "ON_ERROR_STOP=1", "-d", db], input=sql, text=True,
                       stdout=out or subprocess.PIPE, check=True)
    return None if out else r.stdout.strip()


def day_range(day):
    return f"event_ts >= '{day} 00:00+00' and event_ts < '{day + timedelta(days=1)} 00:00+00'"


def archive_day(db, day, bucket, workdir, dry_run):
    n, inp, out, lo, hi = psql(db, f"""
        select count(*), coalesce(sum(input_tokens), 0), coalesce(sum(output_tokens), 0),
               (extract(epoch from min(event_ts)) * 1000000)::bigint, (extract(epoch from max(event_ts)) * 1000000)::bigint
        from inference_event where {day_range(day)}""").split("|")
    expected = {"rows": int(n), "input_tokens": int(inp), "output_tokens": int(out),
                "min_ts_us": int(lo) if lo else None, "max_ts_us": int(hi) if hi else None}

    csv_path, parquet_path = workdir / f"{day}.csv", workdir / f"{day}.parquet"
    with csv_path.open("w") as f:
        psql(db, f"set time zone 'UTC';\n\\copy (select {', '.join(COLUMNS)} from inference_event "
                 f"where {day_range(day)} order by event_ts, event_id) to stdout with (format csv, header)\n", out=f)
    to_parquet(csv_path, parquet_path)
    verify(parquet_path, expected)
    size = parquet_path.stat().st_size
    print(f"{day}: {expected['rows']} rows, {expected['input_tokens']} input and {expected['output_tokens']} output "
          f"tokens, {size} bytes of Parquet, verified")
    if dry_run:
        return

    key = s3_key(day)
    subprocess.run(["aws", "s3", "cp", str(parquet_path), f"s3://{bucket}/{key}", "--only-show-errors"], check=True)
    remote = subprocess.run(["aws", "s3api", "head-object", "--bucket", bucket, "--key", key,
                             "--query", "ContentLength", "--output", "text"],
                            check=True, capture_output=True, text=True).stdout.strip()
    if int(remote) != size:
        raise RuntimeError(f"{day}: s3 object is {remote} bytes, the local file {size}; not dropping")
    dropped = psql(db, f"select archive_inference_day('{day}', {n}, {inp}, {out}, '{key}')")
    print(f"{day}: uploaded to {key}, partition dropped ({dropped} rows)")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--as-of", type=date.fromisoformat, required=True)
    ap.add_argument("--hot-days", type=int, default=2)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--db", default="gpu_m5_week")
    args = ap.parse_args()

    bucket = os.environ.get("LAKE_BUCKET")
    if not bucket and not args.dry_run:
        ap.error("set LAKE_BUCKET (terraform output -raw lake_bucket in infra/)")

    names = psql(args.db, """select c.relname from pg_inherits i join pg_class c on c.oid = i.inhrelid
                             where i.inhparent = 'inference_event'::regclass
                               and c.relname ~ '^inference_event_[0-9]{8}$'""").split()
    archived = [date.fromisoformat(d) for d in psql(args.db, "select day from inference_archive").split()]
    days = days_to_archive([datetime.strptime(s[-8:], "%Y%m%d").date() for s in names],
                           args.as_of, args.hot_days, archived)
    print(f"as of {args.as_of}, {args.hot_days} hot days: archiving {len(days)} day(s)"
          + (" (dry run)" if args.dry_run else ""))
    with tempfile.TemporaryDirectory() as tmp:
        for day in days:
            archive_day(args.db, day, bucket, Path(tmp), args.dry_run)


if __name__ == "__main__":
    main()
