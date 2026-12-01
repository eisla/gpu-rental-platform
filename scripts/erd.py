"""The deck's ERD, click to expand: tables on a grid, FK edges with crow's-foot ends, routed by hand for
the fully expanded view and checked so no edge passes through a box it doesn't belong to. Writes the data
into the deck's `const D = ...;` line, which the slide's script draws: groups collapsed to one node each,
expanded to tables on click.

    python3 scripts/erd.py docs/releasing-prototype/deck/releasing-deck.html"""
import json
import re
import sys
from html import escape

W, H, BW, BH = 1160, 640, 160, 34
PARTIES, HARDWARE, COMMERCIAL, MONEY, INFERENCE = "#a986f9", "#35de9c", "#e7b044", "#5aa9f5", "#f06ba8"
BOX = {  # name: (cx, cy, group colour)
    "party": (480, 50, PARTIES), "payment_instrument": (250, 50, PARTIES),
    "invoice": (860, 50, MONEY), "invoice_line": (1060, 50, MONEY),
    "supply_contract": (100, 270, HARDWARE), "settlement": (860, 160, MONEY), "ledger_entry": (1060, 160, MONEY),
    "listing": (440, 270, COMMERCIAL), "lease": (690, 270, COMMERCIAL), "access_grant": (690, 380, COMMERCIAL),
    "server": (480, 490, HARDWARE), "hardware_event": (690, 490, HARDWARE), "allowed_transition": (900, 490, HARDWARE),
    "usage_hour": (480, 600, HARDWARE),
    "inference_event": (250, 490, INFERENCE), "inference_price": (100, 600, INFERENCE),
}
# (parent, child, label, waypoints, parent end, child end, keys). Ends are participation, min..max, read from
# the schema: a NOT NULL key gives "1" at the parent, a nullable one "0..1"; a unique key gives "0..1" at the
# child. "1..N" only where something enforces it: B4 (a contract covers a server) and I10 (a settlement has legs).
# "taken as" is 0..1 at the lease because I4 only lets an open listing become a lease, which marks it taken.
EDGES = [
    ("party", "payment_instrument", "", [], "1", "0..N"),
    ("party", "invoice", "receives", [], "1", "0..N"),
    ("payment_instrument", "invoice", "", [(250, 12), (860, 12)], "0..1", "0..N"),
    ("invoice", "invoice_line", "", [], "1", "0..N"),
    ("ledger_entry", "invoice_line", "billed in", [], "1", "0..1"),
    ("settlement", "ledger_entry", "legs", [], "1", "1..N"),
    ("party", "ledger_entry", "account", [(555, 95), (1010, 95)], "1", "0..N"),
    ("party", "settlement", "", [(530, 112), (830, 112)], "0..1", "0..N"),
    ("party", "supply_contract", "supplies", [(425, 112), (100, 112)], "1", "0..N"),
    ("supply_contract", "server", "covers", [(100, 440), (410, 440)], "1", "1..N"),
    ("supply_contract", "settlement", "supply payment", [(100, 215), (860, 215)], "0..1", "0..N"),
    ("lease", "settlement", "", [(860, 270)], "0..1", "0..N"),
    ("party", "listing", "holder", [(440, 90)], "1", "0..N"),
    ("party", "lease", "lessor, lessee", [(505, 130), (700, 130)], "1", "0..N", 2),
    ("payment_instrument", "lease", "valid card", [(250, 190), (640, 190)], "0..1", "0..N"),
    ("listing", "lease", "", [(570, 262)], "0..1", "0..1"),
    ("lease", "listing", "", [(570, 280)], "0..1", "0..N"),
    ("server", "listing", "", [(470, 400)], "1", "0..N"),
    ("server", "lease", "", [(530, 330), (630, 330)], "1", "0..N"),
    ("lease", "access_grant", "grants", [], "1", "0..N"),
    ("hardware_event", "access_grant", "scrub before", [], "0..1", "0..N"),
    ("server", "hardware_event", "logs", [], "1", "0..N"),
    ("allowed_transition", "hardware_event", "permits", [], "1", "0..N"),
    ("server", "usage_hour", "", [], "1", "0..N"),
    ("server", "inference_event", "ran on", [], "1", "0..N"),
    ("party", "inference_event", "billed to", [(415, 130), (345, 130), (345, 490)], "1", "0..N"),
    ("inference_price", "inference_event", "", [(250, 600)], "1", "0..N"),
]
# the two keys between listing and lease run side by side; label them as a pair
PAIR_LABEL = '<text class="rl" x="570" y="250" text-anchor="middle">taken as</text><text class="rl" x="570" y="303" text-anchor="middle">re-listed from</text>'
SELF = {"lease": ("parent", "0..1", "0..N", "right"), "ledger_entry": ("reverses", "0..1", "0..1", "left")}
LABEL_AT = {("party", "supply_contract"): (150, 106), ("payment_instrument", "lease"): (262, 184)}   # off the default spot, which sits on another line


def rect(n):
    cx, cy, _ = BOX[n]
    return cx - BW / 2, cy - BH / 2, cx + BW / 2, cy + BH / 2


def clip(n, inside, outside):
    """Where the edge leaves box n towards the next point: straight down/up or across when that point
    is level with the box, otherwise along the line from the centre."""
    x0, y0, x1, y1 = rect(n)
    tx, ty = outside
    if x0 <= tx <= x1 and not y0 <= ty <= y1:
        return tx, (y0 if ty < y0 else y1)
    if y0 <= ty <= y1 and not x0 <= tx <= x1:
        return (x0 if tx < x0 else x1), ty
    (ax, ay), (bx, by) = inside, outside
    ts = []
    for edge, a, d in ((x0, ax, bx - ax), (x1, ax, bx - ax), (y0, ay, by - ay), (y1, ay, by - ay)):
        if d:
            ts.append((edge - a) / d)
    t = min(t for t in ts if t > 0)
    return ax + (bx - ax) * t, ay + (by - ay) * t


def seg_hits_box(p, q, n, pad=3):
    x0, y0, x1, y1 = rect(n)
    x0, y0, x1, y1 = x0 - pad, y0 - pad, x1 + pad, y1 + pad
    for i in range(41):
        t = i / 40
        x, y = p[0] + (q[0] - p[0]) * t, p[1] + (q[1] - p[1]) * t
        if x0 < x < x1 and y0 < y < y1:
            return True
    return False


def end_mark(p, q, spec):
    """Participation mark at p, the point on the box, with the line arriving from q: the max (bar or
    crow's foot) next to the box, the min (circle or bar) further out."""
    dx, dy = q[0] - p[0], q[1] - p[1]
    L = (dx * dx + dy * dy) ** 0.5
    ux, uy = dx / L, dy / L          # along the line, away from the box
    nx, ny = -uy, ux
    at = lambda d, s=0: (p[0] + ux * d + nx * s, p[1] + uy * d + ny * s)
    bar = lambda d: '<line x1="%.1f" y1="%.1f" x2="%.1f" y2="%.1f"/>' % (*at(d, 7), *at(d, -7))
    lo, hi = spec.split("..") if ".." in spec else (spec, spec)
    out = []
    if hi == "N":                    # crow's foot: three prongs meeting 12px out
        out += ['<line x1="%.1f" y1="%.1f" x2="%.1f" y2="%.1f"/>' % (*at(12), *at(0, s)) for s in (-7, 0, 7)]
    else:
        out.append(bar(7))
    if lo == "0":
        out.append('<circle cx="%.1f" cy="%.1f" r="4.5"/>' % at(21.5))
    else:
        out.append(bar(19))
    return out


GROUP = {PARTIES: "Parties", HARDWARE: "Hardware", COMMERCIAL: "Commercial", MONEY: "Money", INFERENCE: "Inference"}


def label_at(path, label):
    """The relationship label, at the middle of the path's longest segment (under it if that's short)."""
    p, q = max(zip(path, path[1:]), key=lambda s: abs(s[1][0] - s[0][0]) + abs(s[1][1] - s[0][1]))
    mx, my = (p[0] + q[0]) / 2, (p[1] + q[1]) / 2
    vertical = p[0] == q[0]
    if not vertical and abs(q[0] - p[0]) < 80:   # a short horizontal can't hold the label: put it under
        my += 32
    return (f'<text class="rl" x="{mx + (6 if vertical else 0):.1f}" y="{my - (0 if vertical else 5):.1f}"'
            f' text-anchor="{"start" if vertical else "middle"}">{escape(label)}</text>')


def edge_drawing(e, problems):
    a, b, label, via, ka, kb = e[:6]
    ca, cb = BOX[a][:2], BOX[b][:2]
    pts = [ca, *via, cb]
    start, end = clip(a, ca, pts[1]), clip(b, cb, pts[-2])
    path = [start, *via, end]
    for p, q in zip(path, path[1:]):
        problems += [f"{a}->{b} crosses {n}" for n in BOX if n not in (a, b) and seg_hits_box(p, q, n)]
    return ('<polyline points="' + " ".join(f"{x:.1f},{y:.1f}" for x, y in path) + '"/>'
            + '<g class="mk">' + "".join(end_mark(start, path[1], ka) + end_mark(end, path[-2], kb)) + "</g>"
            + (label_at(path, label) if label and (a, b) not in LABEL_AT else "")
            + ('<text class="rl" x="%d" y="%d">%s</text>' % (*LABEL_AT[(a, b)], escape(label)) if (a, b) in LABEL_AT else ""))


def self_drawing(n, label, ka, kb, side):
    """A self-reference: a loop under the box's right end."""
    _, _, x1, y1 = rect(n)
    a, b = x1 - 10, x1 - 48
    tx, anchor = (a + 8, "start") if side == "right" else (b - 8, "end")
    return (f'<polyline points="{a:.0f},{y1:.0f} {a:.0f},{y1 + 28:.0f} {b:.0f},{y1 + 28:.0f} {b:.0f},{y1:.0f}"/>'
            + '<g class="mk">' + "".join(end_mark((a, y1), (a, y1 + 28), ka) + end_mark((b, y1), (b, y1 + 28), kb))
            + f'</g><text class="rl" x="{tx:.0f}" y="{y1 + 26:.0f}" text-anchor="{anchor}">{label}</text>')


def notation_key(x=640, y=560):
    """The four participation marks, each on a stub of a table, with what it means."""
    out = [f'<text class="kt" x="{x}" y="{y}">Read each end at the table it touches</text>']
    for i, (spec, words) in enumerate([("1", "exactly one"), ("0..1", "zero or one"),
                                        ("1..N", "one or many"), ("0..N", "zero or many")]):
        bx, by = x + (i % 2) * 260, y + 26 + (i // 2) * 34
        out.append(f'<rect class="ent" x="{bx + 64}" y="{by - 11}" width="14" height="22" rx="3"/>'
                   f'<line class="kl" x1="{bx}" y1="{by}" x2="{bx + 64}" y2="{by}"/>'
                   + '<g class="mk">' + "".join(end_mark((bx + 64, by), (bx, by), spec)) + "</g>"
                   + f'<text class="kd" x="{bx + 90}" y="{by + 5}">{words}</text>')
    return "".join(out)


def data():
    problems = []
    edges = [{"a": e[0], "b": e[1], "keys": e[6] if len(e) > 6 else 1, "draw": edge_drawing(e, problems)} for e in EDGES]
    edges[[e[:2] for e in EDGES].index(("listing", "lease"))]["draw"] += PAIR_LABEL
    groups = {}
    for n, (cx, cy, c) in BOX.items():
        groups.setdefault(GROUP[c], {"colour": c, "tables": []})["tables"].append(n)
    for g in groups.values():   # a collapsed group sits at its tables' centroid
        g["cx"] = round(sum(BOX[t][0] for t in g["tables"]) / len(g["tables"]))
        g["cy"] = round(sum(BOX[t][1] for t in g["tables"]) / len(g["tables"]))
    return problems, {"W": W, "H": H, "BW": BW, "BH": BH,
                      "tables": {n: [cx, cy, GROUP[c]] for n, (cx, cy, c) in BOX.items()},
                      "groups": groups, "edges": edges, "key": notation_key(),
                      "selfs": [{"t": n, "draw": self_drawing(n, *v)} for n, v in SELF.items()]}


if __name__ == "__main__":
    problems, d = data()
    print("\n".join(problems) or "no edge crosses a box")
    print("foreign keys:", sum(e["keys"] for e in d["edges"]) + len(d["selfs"]))
    print({k: (g["cx"], g["cy"], len(g["tables"])) for k, g in d["groups"].items()})
    deck = open(sys.argv[1]).read()
    deck, n = re.subn(r"const D = .*;", lambda _: f"const D = {json.dumps(d)};", deck, count=1)
    assert n == 1, "no `const D = ...;` line in the deck"
    open(sys.argv[1], "w").write(deck)
