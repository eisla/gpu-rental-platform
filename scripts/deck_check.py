"""Check the current deck is ready to publish: no placeholder left, every graphic marker holds its SVG, every
path an Evidence row cites is a tracked file in the repo (the public repo has only those), every #section it
names is a heading in that file, and every #id link lands. Prints one line per problem; exit 1 if there are any.

    uv run python scripts/deck_check.py"""
import re
import subprocess
import sys
from html import unescape
from pathlib import Path

PATHLIKE = re.compile(r"/|\.(sql|md|py|sh|csv|txt|yml|yaml|tf|html|svg)$")


def slug(heading: str) -> str:
    """GitHub's anchor for a Markdown heading: lowercase, punctuation dropped, each space a hyphen."""
    return re.sub(r"[^\w\- ]", "", heading.strip().lower()).replace(" ", "-")


def anchors_of(text: str) -> set[str]:
    return {slug(h) for h in re.findall(r"^#{1,6} +(.+?)\s*$", text, re.M)}


def problems(html: str, files: set[str], anchors: dict[str, set[str]] | None = None) -> list[str]:
    out = [f"placeholder: {unescape(t).strip()}" for t in re.findall(r'class="placeholder"[^>]*>([^<]*)<', html)]

    for name, body in re.findall(r"<!-- graphic:([\w-]+) -->(.*?)<!-- /graphic:\1 -->", html, re.S):
        if "<svg" not in body:
            out.append(f"graphic marker without svg: {name}")

    names = {f.rsplit("/", 1)[-1] for f in files}
    for dd in re.findall(r"<dt>Evidence</dt>\s*<dd>(.*?)</dd>", html, re.S):
        for p in (unescape(c).strip() for c in re.findall(r"<code>(.*?)</code>", dd, re.S)):
            if not PATHLIKE.search(p):
                continue   # a table or function name, not a file
            p, _, frag = p.partition("#")
            if frag and frag not in (anchors or {}).get(p, set()):
                out.append(f"evidence anchor not found: {p}#{frag}")
            found = (p in names) if "/" not in p else (p in files or any(f.startswith(p.rstrip("/") + "/") for f in files))
            if not found:
                out.append(f"evidence path not in repo: {p}")

    # S1–S10 are servers, drawn with a subscript; Amazon S3 is the lake and never is
    out += [f"S3 drawn as a server: S₃{m}" for m in re.findall(r"S<sub>3</sub>(,? (?:lake|Parquet)\w*)", html)]

    ids = set(re.findall(r'\bid="([^"]+)"', html))
    out += [f"link to missing id: #{i}" for i in dict.fromkeys(re.findall(r'href="#([^"]+)"', html)) if i not in ids]
    return out


if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from story_timeline import ROOT, current_deck

    deck = current_deck()
    tracked = set(subprocess.run(["git", "ls-files"], cwd=ROOT, capture_output=True, text=True, check=True).stdout.split())
    anchors = {f: anchors_of((ROOT / f).read_text()) for f in tracked if f.endswith(".md")}
    found = problems(deck.read_text(), tracked, anchors)
    print(f"{deck.relative_to(ROOT)}: {len(found)} problem(s)")
    print("\n".join(found))
    sys.exit(1 if found else 0)
