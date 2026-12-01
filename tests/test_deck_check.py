"""
Tests for the deck's publish check: each check catches its fault, and a clean deck passes.
Run: uv run python -m unittest tests/test_deck_check.py
"""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
from deck_check import problems, slug  # noqa: E402

FILES = {"sql/schema.sql", "docs/design.md", "warehouse/models/marts/fct_lease.sql"}
ANCHORS = {"docs/design.md": {"scope", "the-data-model"}}

CLEAN = """
<section id="a"><a href="#b">next</a>
  <!-- graphic:g --><svg id="g"></svg><!-- /graphic:g -->
  <dl class="outline"><dt>Evidence</dt><dd><code>sql/schema.sql</code>, DQ2 in <code>design.md</code>, <code>docs/design.md#scope</code>;
    <code>warehouse/models/marts/</code>; <code>fct_lease</code></dd></dl>
</section>
<section id="b"><a href="#a">back</a></section>
"""


class DeckCheck(unittest.TestCase):
    def test_clean_deck_passes(self):
        self.assertEqual(problems(CLEAN, FILES, ANCHORS), [])

    def test_anchor_missing(self):
        html = CLEAN.replace("docs/design.md#scope", "docs/design.md#nope")
        self.assertEqual(problems(html, FILES, ANCHORS), ["evidence anchor not found: docs/design.md#nope"])

    def test_slug_follows_github(self):
        self.assertEqual(slug("Retention: DELETE vs DETACH + DROP"), "retention-delete-vs-detach--drop")
        self.assertEqual(slug("Inference, volume and the archive"), "inference-volume-and-the-archive")
        self.assertEqual(slug("Story 1: the owner who rents out idle time (S8)"), "story-1-the-owner-who-rents-out-idle-time-s8")

    def test_placeholder_left(self):
        html = CLEAN.replace("next</a>", 'next</a><div class="placeholder">Chart to come</div>')
        self.assertEqual(problems(html, FILES, ANCHORS), ["placeholder: Chart to come"])

    def test_marker_without_svg(self):
        html = CLEAN.replace('<svg id="g"></svg>', "")
        self.assertEqual(problems(html, FILES, ANCHORS), ["graphic marker without svg: g"])

    def test_evidence_path_missing(self):
        html = CLEAN.replace("sql/schema.sql", "sql/gone.sql").replace("<code>design.md</code>", "<code>nowhere.md</code>")
        self.assertEqual(problems(html, FILES, ANCHORS), ["evidence path not in repo: sql/gone.sql",
                                                 "evidence path not in repo: nowhere.md"])

    def test_amazon_s3_is_not_a_server(self):
        html = CLEAN.replace("next</a>", "next</a> to the S<sub>3</sub> lake, server S<sub>3</sub> busy")
        self.assertEqual(problems(html, FILES, ANCHORS), ["S3 drawn as a server: S₃ lake"])

    def test_dead_link(self):
        html = CLEAN.replace('href="#b"', 'href="#nowhere"')
        self.assertEqual(problems(html, FILES, ANCHORS), ["link to missing id: #nowhere"])


if __name__ == "__main__":
    unittest.main()
