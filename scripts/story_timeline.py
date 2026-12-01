"""Draw the deck's user-story graphics as dark SVG, from the warehouse marts.

The three headline timelines in docs/releasing-prototype/stories.md and the "where everyone went"
flow. Lease bars, listing windows, money and outcome counts come from the marts exported by
scripts/export_marts.py (fct_lease, fct_listing, fct_ledger_entry, fct_server_hour); each scrub and
maintenance block drawn is checked against the server-hour book, so the drawing fails if it disagrees
with the warehouse. Workload lanes are the servers' real trace usage. Access lanes and the moment a
listing was made come from the story spec: the marts carry those as pipeline time.

    uv run python scripts/story_timeline.py      # writes deck/graphics/*.svg and embeds them in the deck
"""

import re
from datetime import datetime, timedelta
from decimal import ROUND_HALF_UP, Decimal
from html import escape
from pathlib import Path

import duckdb

ROOT = Path(__file__).resolve().parent.parent
OUT_DIR = ROOT / "docs/releasing-prototype/deck/graphics"
DECK_DIR = ROOT / "docs/releasing-prototype/deck"
TRACE = ROOT / "cluster-trace-gpu-v2026/outputs"
MARTS = TRACE / "m5/marts"
SERVER = {"S5": "10aa91f9edb3ffdcff03dd2cbd0078b2", "S6": "156f75f2b2552a7a1a50df1bda7f91ed",
          "S8": "86cfb89bda27c54a27d9d57137972f87"}
duckdb.sql("set TimeZone = 'UTC'")   # marts carry UTC timestamps; read them back as UTC, not local time
TRACE_DAY0 = datetime(2026, 1, 1)
START, END = datetime(2026, 4, 20), datetime(2026, 4, 27)

# Dark palette: brand-inspired hues stepped into the dark-surface band and checked with the
# dataviz validator (all pairs, CVD and normal vision, >= 3:1 on the surface).
SURFACE, INK, INK_2, GRID, NEUTRAL = "#1a1a1a", "#f3f3f3", "#b4b4ba", "#2a2a2e", "#8a8a90"
OWNER, RENTER, PLATFORM = "#756ef7", "#c4861c", "#1fae7a"


def t(s: str) -> datetime:
    return datetime.fromisoformat("2026-" + s)


def whole(v) -> Decimal:
    return Decimal(str(v)).quantize(Decimal("1"), ROUND_HALF_UP)


def dollars(v) -> str:
    """Whole dollars for the main deck, half up; the ledger and the appendix keep cents."""
    w = whole(v)
    return f"{'−' if w < 0 else ''}${abs(w):,}"


def exact(v) -> str:
    """The ledger's amount for a tooltip: its 4 decimal places, trailing zeros dropped down to cents."""
    q = Decimal(str(v)).quantize(Decimal("0.0001"), ROUND_HALF_UP)
    s = f"{abs(q):,.4f}".rstrip("0")
    s += "0" * (2 - len(s.split(".")[1]))
    return f"{'−' if q < 0 else ''}${s}"


def hhmm(ts: datetime) -> str:
    return ts.strftime("%a %d %H:%M")


def server_usage(server_id: str):
    rows = duckdb.sql(f"""
        select day * 24 + hour, occupancy from read_csv_auto('{TRACE / "select_servers.csv"}')
        where server_id = '{server_id}' order by 1
    """).fetchall()
    return [(TRACE_DAY0 + timedelta(hours=h), float(o)) for h, o in rows]


def inference_traffic(until: datetime):
    """The trace's hourly genai + embedding pods, scaled to the week's peak, cut at `until`."""
    rows = duckdb.sql(f"""
        select day * 24 + hour, sum(pods) from read_csv_auto('{TRACE / "inference_pods_hour.csv"}')
        group by 1 order by 1
    """).fetchall()
    peak = max(p for _, p in rows)
    hours = ((TRACE_DAY0 + timedelta(hours=h), p / peak) for h, p in rows)
    return [(ts, v) for ts, v in hours if ts < until]


# ---- the marts --------------------------------------------------------------------------------

def mart(name: str) -> str:
    return f"read_csv_auto('{MARTS / (name + '.csv')}')"


def naive(ts: datetime) -> datetime:
    return ts.replace(tzinfo=None)


def lease(server: str, lessee: str):
    """(lease_id, start, end) of the one lease the party (current name) holds on the server."""
    (lid, a, b), = duckdb.sql(f"""
        select l.lease_id, l.period_start, l.period_end from {mart('fct_lease')} l
        join {mart('dim_party')} p on p.party_id = l.lessee_id
        where l.server_id = '{SERVER[server]}' and p.name = '{lessee}'""").fetchall()
    return lid, naive(a), naive(b)


def bar(cls, server, lessee, label):
    _, a, b = lease(server, lessee)
    return (cls, a, b, label)


def listed_for(server, lessee):
    """The offer window of the listing the lease took."""
    (a, b), = duckdb.sql(f"select offer_start, offer_end from {mart('fct_listing')} "
                         f"where lease_id = {lease(server, lessee)[0]}").fetchall()
    return naive(a), naive(b)


def settlements(server, lessee, kind):
    """Per settlement of the lease: (day, billable minutes, charge, lessor credit, take)."""
    rows = duckdb.sql(f"""
        select settled_start, max(billable_minutes),
               sum(amount) filter (where entry_type = 'charge'),
               coalesce(sum(amount) filter (where entry_type = 'lessor_credit'), 0),
               coalesce(sum(amount) filter (where entry_type = 'take'), 0)
        from {mart('fct_ledger_entry')}
        where lease_id = {lease(server, lessee)[0]} and kind = '{kind}'
        group by settlement_id, settled_start order by settled_start""").fetchall()
    return [(naive(d).strftime("%m-%d"), int(m), float(c), float(cr), float(tk)) for d, m, c, cr, tk in rows]


def inference_take():
    """The Platform's inference take per day, both customers (inference isn't attributed to a server: R3)."""
    rows = duckdb.sql(f"""
        select settled_start, sum(amount) from {mart('fct_ledger_entry')}
        where settlement_type = 'inference' and entry_type = 'take' group by 1""").fetchall()
    return {naive(d).strftime("%m-%d"): float(v) for d, v in rows}


def block(server, cls, a, b, label, anchor):
    """A hardware block, checked against the book: its hours hold exactly its minutes of that state."""
    col = {"scrub": "scrubbing_minutes", "maint": "out_of_service_minutes"}[cls]
    (got,), = duckdb.sql(f"""
        select sum({col}) from {mart('fct_server_hour')} where server_id = '{SERVER[server]}'
          and hour_start >= '{a:%Y-%m-%d %H}:00' and hour_start < '{b:%Y-%m-%d %H:%M}'""").fetchall()
    want = (b - a) / timedelta(minutes=1)
    assert got == want, f"{server} {cls} {a}-{b}: the book has {got} minutes, the drawing {want}"
    return (cls, a, b, label, anchor)


def story3_money():
    """Platform revenue on S4 and S5 per day: Q's lease credited to the Platform, plus the inference take."""
    q = {d: (m, cr) for d, m, _, cr, _ in settlements("S5", "Owner Q", "charge")}
    take = inference_take()
    days = []
    for n in range(7):
        d = (START + timedelta(days=n)).strftime("%m-%d")
        m, cr = q.get(d, (0, 0.0))
        days.append((d, m, cr + take.get(d, 0), cr, take.get(d, 0)))
    return days


# ---- the three stories, from stories.md -------------------------------------------------------

# The data names story 2's renter 'Renter S'; the deck says Renter X, so the renter never reads as server S6.
RENTER_X = "Renter S"


def stories():
    """The three stories, built on call: they read the marts and the trace extract, so importing this module reads nothing."""
    return {
    "story1-timeline": {
        "title": "Story 1: the owner who rents out idle time",
        "lanes": [
            ("area", "Owner O's workload", {"series": server_usage("86cfb89bda27c54a27d9d57137972f87"), "cls": "own",
                                            "note": (t("04-22 20:00"), "workload stops Wed 20:00")}),
            ("bars", "Primary lease", [bar("own", "S8", "Owner O", "Owner O · fixed · pays $72 a day")]),
            ("listing", "Listing", {"cls": "own", "window": listed_for("S8", "R Labs"),
                                    "at": t("04-22 21:00"), "note": "O lists the idle days"}),
            ("bars", "Re-lease", [bar("rent", "S8", "R Labs", "Renter R · fixed · $0.05/min")]),
            ("access", "Who has access", [("own", t("04-20 00:00"), t("04-23 00:00")), ("rent", t("04-23 00:30"), t("04-26 12:00")),
                                          ("own", t("04-26 12:30"), t("04-27 00:00"))]),
            ("hardware", "Hardware", {"blocks": [block("S8", "scrub", t("04-23 00:00"), t("04-23 00:30"), "handover: revoke · scrub · grant", "start"),
                                                 block("S8", "scrub", t("04-26 12:00"), t("04-26 12:30"), "R leaves: scrub · O back", "end")]}),
            ("money", "R's daily charge", {"days": settlements("S8", "R Labs", "charge"),
                                            "credit_to": "O", "refunds": settlements("S8", "R Labs", "refund")}),
        ],
        "legend": [("own", "Owner O"), ("rent", "Renter R"), ("plat", "Platform take"), ("scrub", "Scrub")],
        "takeaway": "Week: R pays $251 · O credited $188, so O's idle days cost $316, not $504 · "
                    "Platform earns $567 from S8, not $504",
    },
    "story2-timeline": {
        "title": "Story 2: maintenance during a re-lease",
        "lanes": [
            ("area", "Owner P's workload", {"series": server_usage("156f75f2b2552a7a1a50df1bda7f91ed"), "cls": "own",
                                            "note": (t("04-21 13:00"), "workload stops Tue 13:00")}),
            ("bars", "Primary lease", [bar("own", "S6", "Owner P", "Owner P · fixed · pays $72 a day")]),
            ("listing", "Listing", {"cls": "own", "window": listed_for("S6", RENTER_X),
                                    "at": t("04-21 15:00"), "note": "P lists the idle days"}),
            ("bars", "Re-lease", [bar("rent", "S6", RENTER_X, "Renter X · fixed · $0.05/min")]),
            ("access", "Who has access", [("own", t("04-20 00:00"), t("04-22 00:00")), ("rent", t("04-22 00:30"), t("04-26 00:00")),
                                          ("own", t("04-26 00:30"), t("04-27 00:00"))]),
            ("hardware", "Hardware", {"blocks": [block("S6", "scrub", t("04-22 00:00"), t("04-22 00:30"), "handover to X", "start"),
                                                 block("S6", "maint", t("04-24 08:00"), t("04-24 14:00"), "unplanned maintenance, 6 h", "start"),
                                                 block("S6", "scrub", t("04-26 00:00"), t("04-26 00:30"), "X leaves: scrub · P back", "end")]}),
            ("money", "X's daily charge", {"days": settlements("S6", RENTER_X, "charge"),
                                            "credit_to": "P", "refunds": settlements("S6", RENTER_X, "refund")}),
        ],
        "legend": [("own", "Owner P"), ("rent", "Renter X"), ("plat", "Platform take"), ("scrub", "Scrub"), ("maint", "Maintenance")],
        "takeaway": "Maintenance costs the Platform $22.50 · X refunded $18.00 · P refunded $18.00 and loses $13.50 credit · "
                    "every settlement still balances",
    },
    "story3-timeline": {
        "title": "Story 3: inference fills the gaps",
        "lanes": [
            ("area", "Inference on S5", {"series": inference_traffic(t("04-23 23:00")), "cls": "plat",
                                        "note": (t("04-23 23:30"), "recalled Thu 23:30")}),
            ("bars", "Capacity lease", [bar("plat", "S5", "the Platform", "Platform · spot · price 0 · no settlement")]),
            ("listing", "Listing", {"cls": "plat", "window": listed_for("S5", "Owner Q"),
                                    "at": t("04-23 23:00"), "note": "Q takes it; recall notice 30 min"}),
            ("bars", "Owner Q's lease", [bar("own", "S5", "Owner Q", "Owner Q · fixed · $72 a day")]),
            ("access", "Who runs on it", [("plat", t("04-20 00:00"), t("04-23 23:30")), ("own", t("04-24 00:00"), t("04-27 00:00"))]),
            ("hardware", "Hardware", {"blocks": [block("S5", "scrub", t("04-23 23:30"), t("04-24 00:00"),
                                                  "scrub outside any lease: the Platform's cost", "end")]}),
            ("money", "Platform revenue, S4 and S5", {"days": story3_money(), "credit_to": "the Platform from Q",
                                                      "leg_labels": False, "refunds": [],
                                                      "note": "inference take is both customers on S4 and S5: it isn't attributed to a server yet (R3)"}),
        ],
        "legend": [("plat", "Platform: capacity lease, inference take"), ("own", "Owner Q: lease, charge"), ("scrub", "Scrub")],
        "takeaway": f"Week: inference take {dollars(sum(inference_take().values()))} · then Q's $72 a day from the recall · "
                    "nobody leased S4 or S5, so all of it is new revenue",
    },
}

# ---- drawing ----------------------------------------------------------------------------------

W, LEFT, RIGHT = 1200, 200, 1170
TOP, LANE_H, BAR_H, GAP = 104, 46, 16, 2
MONEY_H = 140


def x(ts: datetime) -> float:
    return LEFT + (ts - START) / (END - START) * (RIGHT - LEFT)


def rect(cls, x0, x1, yc, h, tip, r=4):
    w = max(x1 - x0, 1.5)
    return (f'<rect class="{cls}" x="{x0:.1f}" y="{yc - h / 2:.1f}" width="{w:.1f}" height="{h}" rx="{min(r, w / 2):.1f}">'
            f"<title>{escape(tip)}</title></rect>")


def text(x0, y, s, cls="note", anchor="start"):
    """A label; a server name like S8 is drawn as S with a subscript 8."""
    body = re.sub(r"\bS(\d+)\b", r'S<tspan class="sub" baseline-shift="sub" font-size="62%">\1</tspan>', escape(s))
    return f'<text class="{cls}" x="{x0:.1f}" y="{y:.1f}" text-anchor="{anchor}">{body}</text>'


def draw(gid, story) -> str:
    lanes = story["lanes"]
    height = TOP + LANE_H * (len(lanes) - 1) + MONEY_H + 40
    out = []

    def ly(i):
        return TOP + i * LANE_H

    for d in range(8):
        day = START + timedelta(days=d)
        out.append(f'<line class="gridline" x1="{x(day):.1f}" x2="{x(day):.1f}" y1="{TOP - 24}" y2="{height - 34}"/>')
        if d < 7:
            out.append(text(x(day + timedelta(hours=12)), TOP - 32, day.strftime("%a %-d Apr"), "axis", "middle"))

    for i, (kind, name, spec) in enumerate(lanes):
        y = ly(i)
        out.append(text(LEFT - 14, y + 5, name, "lane", "end"))

        if kind == "area":
            y0, hgt = y + 16, 32
            pts = [(x(ts), y0 - v * hgt, x(ts + timedelta(hours=1))) for ts, v in spec["series"]]
            d = f"M{pts[0][0]:.1f},{y0}" + "".join(f" L{a:.1f},{b:.1f} L{c:.1f},{b:.1f}" for a, b, c in pts) + f" L{pts[-1][2]:.1f},{y0} Z"
            out.append(f'<path class="area {spec["cls"]}-area" d="{d}"><title>{escape(name)}, by hour (trace)</title></path>')
            out.append(f'<line class="baseline" x1="{LEFT}" x2="{RIGHT}" y1="{y0}" y2="{y0}"/>')
            at, note = spec["note"]
            out.append(text(x(at) + 8, y + 4, note))

        elif kind == "bars":
            for cls, a, b, label in spec:
                out.append(rect(cls, x(a), x(b), y, BAR_H, f"{label}: {hhmm(a)} to {hhmm(b)}"))
                out.append(text(x(a) + 10, y + 4.5, label, "on-bar"))

        elif kind == "listing":
            a, b = spec["window"]
            out.append(rect(f'listing {spec["cls"]}-line', x(a), x(b), y, BAR_H, f"Listed window {hhmm(a)} to {hhmm(b)}"))
            out.append(f'<circle class="{spec["cls"]} dot" cx="{x(spec["at"]):.1f}" cy="{y}" r="4.5"><title>Listed {hhmm(spec["at"])}</title></circle>')
            out.append(text(x(spec["at"]) - 10, y + 4.5, spec["note"], "note", "end"))

        elif kind == "access":
            for cls, a, b in spec:
                out.append(rect(cls, x(a) + GAP / 2, x(b) - GAP / 2, y, 10, f"{hhmm(a)} to {hhmm(b)}", r=3))

        elif kind == "hardware":
            out.append(f'<line class="in-service" x1="{LEFT}" x2="{RIGHT}" y1="{y}" y2="{y}"/>')
            out.append(text(LEFT + 6, y - 10, "in service"))
            for cls, a, b, label, anchor in spec["blocks"]:
                w = max(x(b) - x(a), 7)  # a 30-minute scrub is ~3 units wide; the tooltip has exact times
                out.append(rect(cls, x(a), x(a) + w, y, 20, f"{label}: {hhmm(a)} to {hhmm(b)}", r=2))
                if cls == "scrub":
                    out.append(f'<line class="handover" x1="{x(a):.1f}" x2="{x(a):.1f}" y1="{ly(1) - 14}" y2="{y + 12}"/>')
                if cls == "maint":   # above the line, so it never meets the scrub labels below
                    out.append(text(x(a) + w / 2, y - 16, label, "note", "middle"))
                else:
                    lx = x(a) + w + 6 if anchor == "start" else x(a) - 6
                    out.append(text(lx, y + 28, label, "note", anchor))

        elif kind == "money":
            base = y + 84
            scale = 56 / max(c for _, _, c, _, _ in spec["days"])
            bw = 38
            credit_cls = spec.get("credit_cls", "own")
            first = next(d for d, _, _, cr, tk in spec["days"] if cr and tk)
            for day, minutes, charge, credit, take in spec["days"]:
                cx = x(t(day + " 12:00"))
                hc, ht = credit * scale, take * scale
                out.append(f'<rect class="{credit_cls}" x="{cx - bw / 2:.1f}" y="{base - hc:.1f}" width="{bw}" height="{hc:.1f}">'
                           f"<title>{day}, {minutes} billable minutes: credit to {spec['credit_to']} {exact(credit)}</title></rect>")
                top = base - hc
                if take:
                    top = base - hc - (GAP if hc else 0) - ht
                    out.append(f'<rect class="plat" x="{cx - bw / 2:.1f}" y="{top:.1f}" width="{bw}" height="{ht:.1f}" rx="3">'
                               f"<title>{day}: Platform take {exact(take)}</title></rect>")
                out.append(text(cx, top - 7, dollars(charge), "value", "middle"))
                if day == first and take and spec.get("leg_labels", True):
                    out.append(text(cx - bw / 2 - 8, base - hc / 2 + 4, f"to {spec['credit_to']} {dollars(credit)}", "note", "end"))
                    out.append(text(cx - bw / 2 - 8, base - hc - GAP - ht / 2 + 4,
                                    f"take {dollars(whole(charge) - whole(credit))}", "note", "end"))
            for day, minutes, charge, credit, take in spec["refunds"]:
                cx = x(t(day + " 12:00")) + bw / 2 + 10
                hc, ht = -credit * scale, -take * scale
                out.append(f'<rect class="{credit_cls} refund" x="{cx:.1f}" y="{base + GAP:.1f}" width="{bw}" height="{hc:.1f}">'
                           f"<title>{day}: refund, credit to {spec['credit_to']} {exact(credit)}</title></rect>")
                out.append(f'<rect class="plat refund" x="{cx:.1f}" y="{base + GAP + hc + GAP:.1f}" width="{bw}" height="{ht:.1f}" rx="3">'
                           f"<title>{day}: refund, Platform take {exact(take)}</title></rect>")
                out.append(text(cx + bw + 8, base + GAP + (hc + ht) / 2 + 8, f"refund {dollars(charge)} for {minutes} min", "value"))
            out.append(f'<line class="baseline" x1="{LEFT}" x2="{RIGHT}" y1="{base}" y2="{base}"/>')
            if spec.get("note"):
                out.append(text(LEFT + 6, base + 24, spec["note"]))

    lx = LEFT
    for cls, label in story["legend"]:
        out.append(f'<rect class="{cls}" x="{lx}" y="16" width="14" height="14" rx="3"/>')
        out.append(text(lx + 20, 28, label, "legend"))
        lx += 34 + len(label) * 7.4

    out.append(text(RIGHT, height - 10, story["takeaway"], "takeaway", "end"))

    return svg(gid, story["title"], height, "\n".join(out))


def svg(name, title, height, body) -> str:
    """One self-contained SVG. Its CSS is scoped to its id and its ids are prefixed, so several can sit
    inline in the deck without clashing with each other or with the deck's own classes."""
    css = re.sub(r"(^|\n)  (\S)", lambda m: f"{m.group(1)}  #{name} {m.group(2)}", STYLE).replace(", .", f", #{name} .").replace("} .", f"}} #{name} .")
    return f"""<svg id="{name}" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {height}" role="img" aria-label="{escape(title)}">
<title>{escape(title)}</title>
<defs>
  <pattern id="{name}-hatch" width="6" height="6" patternUnits="userSpaceOnUse" patternTransform="rotate(45)">
    <rect width="6" height="6" fill="{SURFACE}"/><line x1="0" y1="0" x2="0" y2="6" stroke="{NEUTRAL}" stroke-width="3"/>
  </pattern>
</defs>
<style>
{css.replace("url(#hatch)", f"url(#{name}-hatch)")}
</style>
{body}
</svg>
"""


STYLE = f"""
  {{ background: {SURFACE}; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }}
  .gridline {{ stroke: {GRID}; stroke-width: 1; }}
  .baseline {{ stroke: {NEUTRAL}; stroke-width: 1; }}
  .axis {{ fill: {INK_2}; font-size: 16px; }}
  .lane {{ fill: {INK}; font-size: 17px; font-weight: 600; }}
  .legend {{ fill: {INK}; font-size: 16px; }}
  .note {{ fill: {INK_2}; font-size: 15px; }}
  .value {{ fill: {INK}; font-size: 15px; font-weight: 600; }}
  .on-bar {{ fill: #ffffff; font-size: 15px; font-weight: 600; }}
  .takeaway {{ fill: {INK}; font-size: 17px; font-weight: 600; }}
  .own {{ fill: {OWNER}; }} .rent {{ fill: {RENTER}; }} .plat {{ fill: {PLATFORM}; }}
  .dot {{ stroke: {SURFACE}; stroke-width: 2; }}
  .listing {{ fill: none; stroke-width: 2; stroke-dasharray: 6 4; }}
  .own-line {{ stroke: {OWNER}; }} .plat-line {{ stroke: {PLATFORM}; }}
  .area {{ fill-opacity: .3; stroke-width: 1.5; }}
  .own-area {{ fill: {OWNER}; stroke: {OWNER}; }} .plat-area {{ fill: {PLATFORM}; stroke: {PLATFORM}; }}
  .in-service {{ stroke: {NEUTRAL}; stroke-width: 2; }}
  .scrub {{ fill: {NEUTRAL}; stroke: {SURFACE}; stroke-width: 1; }}
  .maint {{ fill: url(#hatch); stroke: {INK_2}; stroke-width: 1; }}
  .refund {{ opacity: .7; }}
  .sub {{ font-weight: 400; }}
  .handover {{ stroke: {INK_2}; stroke-width: 1; stroke-dasharray: 2 3; }}
  .cell, .cell-key {{ fill: {OWNER}; shape-rendering: crispEdges; }}
  .segment {{ fill: #3a3a42; }} .segment.headline {{ fill: {PLATFORM}; fill-opacity: .55; }}
"""


# ---- where everyone went ----------------------------------------------------------------------

# Which stories each outcome holds; the headline ones are highlighted. Counts come from the marts.
TAGS = {
    "taken": ("O's and P's re-listings (stories 1, 2), Q's take on S5 (story 3), the week's primary leases", True),
    "withdrawn": ("V on S7 (appendix)", False),
    "expired": ("the Platform on S10 (appendix)", False),
    "from a listing": ("the 13 taken listings: every primary lease and re-lease", False),
    "capacity lease": ("the Platform on S4 and S5 (story 3)", True),
    "ended at term": ("R and X's re-leases (stories 1, 2), the owners", True),
    "recalled": ("the Platform on S5 (story 3), T on S9 (appendix)", True),
    "ended early": ("Y on S10 (appendix)", False),
    "cancelled": ("W on S7 (appendix)", False),
}


def outcomes():
    listing = dict(duckdb.sql(f"select status, count(*) from {mart('fct_listing')} group by 1").fetchall())
    source = dict(duckdb.sql(f"select case when listing_id is null then 'capacity lease' else 'from a listing' end, count(*) "
                             f"from {mart('fct_lease')} group by 1").fetchall())
    ending = dict(duckdb.sql(f"""select case when status = 'cancelled' then 'cancelled'
                                             when end_reason = 'term_end' then 'ended at term'
                                             when end_reason = 'lessor_recalled' then 'recalled'
                                             when end_reason = 'lessee_terminated' then 'ended early'
                                             else end_reason end, count(*) from {mart('fct_lease')} group by 1""").fetchall())
    return [("Listings", [(k, listing.get(k, 0)) for k in ("taken", "withdrawn", "expired")]),
            ("Leases, by source", [(k, source.get(k, 0)) for k in ("from a listing", "capacity lease")]),
            ("Leases, by ending", [(k, ending.get(k, 0)) for k in ("ended at term", "recalled", "ended early", "cancelled")])]


def draw_outcomes() -> str:
    rows = outcomes()
    unit = (RIGHT - LEFT) / max(sum(n for _, n in segs) for _, segs in rows)
    out, row_y = [], [80, 240, 400]
    for (name, segs), y in zip(rows, row_y):
        out.append(text(LEFT - 14, y + 18, f"{name} ({sum(n for _, n in segs)})", "lane", "end"))
        x0, narrow = LEFT, 0
        for k, n in segs:
            if not n:
                continue
            tag, headline = TAGS[k]
            w = n * unit - GAP
            out.append(f'<rect class="segment{" headline" if headline else ""}" x="{x0:.1f}" y="{y}" width="{w:.1f}" height="28" rx="4">'
                       f"<title>{escape(f'{k}: {n} · {tag}')}</title></rect>")
            if w > 120:
                out.append(text(x0 + 8, y + 19, f"{k} {n}", "on-bar"))
            else:   # too narrow to hold its name: above the bar, staggered so neighbours don't collide
                narrow += 1
                out.append(text(x0 + 2, y - 8 - 15 * (narrow % 2 == 0), f"{k} {n}", "value"))
            x0 += n * unit
    # what each outcome holds, listed under its row
    for (name, segs), y in zip(rows, row_y):
        for j, (k, n) in enumerate(s for s in segs if s[1]):
            out.append(text(LEFT, y + 50 + j * 18, f"{k} {n}: {TAGS[k][0]}", "note"))
    out.append(f'<rect class="segment headline" x="{LEFT}" y="16" width="14" height="14" rx="3"/>')
    out.append(text(LEFT + 20, 28, "holds a headline story", "legend"))
    out.append(text(RIGHT, 560, "Every listing and lease of the week, from the warehouse: nothing is left open", "takeaway", "end"))
    return svg("where-everyone-went", "Where everyone went: the week's listings and leases by outcome", 580, "\n".join(out))


# ---- a real week of usage --------------------------------------------------------------------

# The 10 servers in sql/seed/servers.sql, by the group sql/select_servers.sql picked them for (design.md), busiest first.
HEAT_ROWS = [("mostly busy", ["S1", "S2", "S3"]), ("shift", ["S8"]), ("mixed", ["S6", "S7", "S9", "S10"]), ("mostly idle", ["S4", "S5"])]
HEAT_IDS = {"S1": "00f509cd67a95b901927d5b44114c267", "S2": "01d2b8176e74c06f0290b21d07cf2450",
            "S3": "03a8ae2510da6695ac776e8924c81053", "S4": "046aba367f05ecb5a6f10e3098ad1b38",
            "S5": SERVER["S5"], "S6": SERVER["S6"], "S7": "373437ca6b7b45027d5b4032a6ffcf36", "S8": SERVER["S8"],
            "S9": "a3a56d5ea53526f3d789faa8c45796eb", "S10": "cd534d490362697558ff53451ee450f7"}
HEAT_STORY = {"S8": "story 1", "S6": "story 2", "S4": "story 3", "S5": "story 3"}


def draw_heatmap() -> str:
    """Occupancy of the 10 servers, hour by hour: one hue whose opacity is the occupancy (0 recedes into the
    surface). Occupancy and GPU-hours are capped at the server's GPUs (DQ2: a workaround, not part of the story)."""
    rows = duckdb.sql(f"""
        select server_id, day * 24 + hour, occupancy, used_gpu_hours, capacity_gpu_hours
        from read_csv_auto('{TRACE / "select_servers.csv"}') order by 1, 2
    """).fetchall()
    by_server = {}
    for sid, h, occ, used, cap in rows:
        by_server.setdefault(sid, []).append((TRACE_DAY0 + timedelta(hours=h), float(occ), float(used), int(cap)))

    top, row_h, cell_h, group_gap = 96, 26, 22, 14
    cw = (RIGHT - LEFT) / 168
    out, y = [], top
    for group, letters in HEAT_ROWS:
        out.append(text(LEFT - 196, y + cell_h / 2 + 5, group, "note", "start"))
        for letter in letters:
            hours = by_server[HEAT_IDS[letter]]
            assert len(hours) == 168 and hours[0][0] == START, f"server {letter}: not the week of 20 Apr"
            out.append(text(LEFT - 14, y + cell_h / 2 + 5, letter, "lane", "end"))
            if letter in HEAT_STORY:
                out.append(text(LEFT - 48, y + cell_h / 2 + 5, HEAT_STORY[letter], "note", "end"))
            for i, (ts, occ, used, cap) in enumerate(hours):
                tip = f"{letter} · {ts:%a %-d Apr %H:%M} · occupancy {occ:.0%} · {min(used, cap):g} of {cap} GPU-hours"
                out.append(f'<rect class="cell" x="{LEFT + i * cw:.1f}" y="{y:.1f}" width="{cw:.2f}" height="{cell_h}" '
                           f'fill-opacity="{max(occ, .04):.2f}"><title>{escape(tip)}</title></rect>')
            y += row_h
        y += group_gap
    bottom = y - group_gap - (row_h - cell_h)

    for d in range(8):
        day = START + timedelta(days=d)
        out.append(f'<line class="gridline" x1="{x(day):.1f}" x2="{x(day):.1f}" y1="{top - 8}" y2="{bottom + 8}"/>')
        if d < 7:
            out.append(text(x(day + timedelta(hours=12)), top - 16, day.strftime("%a %-d Apr"), "axis", "middle"))

    # legend: the occupancy ramp
    for k in range(11):
        out.append(f'<rect class="cell-key" x="{LEFT + k * 14}" y="16" width="14" height="14" fill-opacity="{max(k / 10, .04):.2f}"/>')
    out.append(text(LEFT, 46, "0%", "note"))
    out.append(text(LEFT + 154, 46, "100% of 8 GPUs", "note", "end"))
    out.append(text(LEFT + 166, 28, "occupancy, by hour", "legend"))
    return svg("real-week-heatmap", "A real week of usage: 10 servers by hour, 20 to 26 April", bottom + 20, "\n".join(out))


def current_deck(deck_dir: Path = DECK_DIR) -> Path:
    """The one deck at the top of deck/ (subfolders don't count)."""
    decks = sorted(deck_dir.glob("releasing-deck*.html"))
    if len(decks) != 1:
        raise SystemExit(f"expected one releasing-deck*.html in {deck_dir}, found {[d.name for d in decks]}")
    return decks[0]


def embed(deck: str, name: str, svg_text: str) -> str:
    """Replace the graphic between <!-- graphic:name --> and <!-- /graphic:name --> in the deck."""
    pattern = re.compile(rf"(<!-- graphic:{name} -->).*?(<!-- /graphic:{name} -->)", re.S)
    assert pattern.search(deck), f"no <!-- graphic:{name} --> marker in the deck"
    return pattern.sub(lambda m: m.group(1) + "\n" + svg_text + m.group(2), deck)


if __name__ == "__main__":
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    graphics = {name: draw(name, story) for name, story in stories().items()} | {"where-everyone-went": draw_outcomes(),
                                                                                   "real-week-heatmap": draw_heatmap()}
    DECK = current_deck()
    deck = DECK.read_text()
    for name, svg_text in graphics.items():
        (OUT_DIR / f"{name}.svg").write_text(svg_text)
        deck = embed(deck, name, svg_text)
        print(f"wrote {(OUT_DIR / name).relative_to(ROOT)}.svg")
    DECK.write_text(deck)
    print(f"embedded {len(graphics)} graphics in {DECK.relative_to(ROOT)}")
