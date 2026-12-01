"""Export the marts the deck draws from, as CSV, so the deck's graphics need no live warehouse.
  scripts/start_ssm.sh redshift      # other terminal
  uv run python scripts/export_marts.py
Writes cluster-trace-gpu-v2026/outputs/m5/marts/<name>.csv (gitignored). The server-hour book is cut to
the prototype's week; the rest are whole tables, a few hundred rows each.
"""
import csv
import json
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "cluster-trace-gpu-v2026/outputs/m5/marts"
WEEK = "hour_start >= '2026-04-20' and hour_start < '2026-04-27'"
QUERIES = {
    "fct_server_hour": f"select * from {{{{ ref('fct_server_hour') }}}} where {WEEK}",
    "fct_lease": "select * from {{ ref('fct_lease') }}",
    "fct_listing": "select * from {{ ref('fct_listing') }}",
    "fct_ledger_entry": "select * from {{ ref('fct_ledger_entry') }}",
    "economics_server_month": "select * from {{ ref('economics_server_month') }} where month_start = '2026-04-01'",
    "dim_party": "select * from {{ ref('dim_party') }}",
}


def show(sql):
    run = subprocess.run([ROOT / "scripts/dbt.sh", "show", "--inline", sql, "--limit", "100000",
                          "--output", "json", "--log-format", "json"], capture_output=True, text=True, check=True)
    for line in run.stdout.splitlines():
        try:
            preview = json.loads(line).get("data", {}).get("preview")
        except ValueError:
            continue
        if preview is not None:
            return json.loads(preview) if isinstance(preview, str) else preview
    raise RuntimeError(f"no rows in dbt output for: {sql}")


OUT.mkdir(parents=True, exist_ok=True)
for name, sql in QUERIES.items():
    rows = show(sql)
    with (OUT / f"{name}.csv").open("w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0]))
        w.writeheader()
        w.writerows(rows)
    print(f"{name}: {len(rows)} rows")
