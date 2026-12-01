"""
Tests for the deck graphics generator: it finds the current deck, embeds only between
its markers, and the heatmap draws every server-hour of the week.
Run: uv run python -m unittest tests/test_story_timeline.py
"""
import re
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
import story_timeline as st  # noqa: E402


class CurrentDeck(unittest.TestCase):
    def deck_dir(self, *names):
        d = Path(tempfile.mkdtemp())
        (d / "old").mkdir()
        (d / "old/releasing-deck.html").write_text("")   # a subfolder never counts
        for n in names:
            (d / n).write_text("")
        return d

    def test_single_top_level_deck(self):
        d = self.deck_dir("releasing-deck.html")
        self.assertEqual(st.current_deck(d), d / "releasing-deck.html")

    def test_no_deck_fails(self):
        with self.assertRaises(SystemExit):
            st.current_deck(self.deck_dir())

    def test_two_decks_fail(self):
        with self.assertRaises(SystemExit):
            st.current_deck(self.deck_dir("releasing-deck.html", "releasing-deck-copy.html"))


class Embed(unittest.TestCase):
    DECK = "a <!-- graphic:x -->old<!-- /graphic:x --> b <!-- graphic:y -->keep<!-- /graphic:y --> c"

    def test_replaces_only_between_its_markers(self):
        out = st.embed(self.DECK, "x", "<svg/>")
        self.assertEqual(out, "a <!-- graphic:x -->\n<svg/><!-- /graphic:x --> b <!-- graphic:y -->keep<!-- /graphic:y --> c")

    def test_missing_marker_fails(self):
        with self.assertRaises(AssertionError):
            st.embed(self.DECK, "z", "<svg/>")


NO_DATA = "needs the trace extracts and marts: README, Run it"
HAS_DATA = (st.TRACE / "select_servers.csv").exists() and st.MARTS.exists()


class Import(unittest.TestCase):
    def test_import_reads_no_data(self):
        # deck_check imports this module for current_deck(); a fresh clone has no trace data, so import must not read any
        import importlib
        from unittest import mock
        real = st.duckdb.sql
        def no_reads(q, *a, **k):
            assert "read_csv" not in q and "read_parquet" not in q, "read data at import"
            return real(q, *a, **k)
        with mock.patch("duckdb.sql", side_effect=no_reads):
            importlib.reload(st)


class Dollars(unittest.TestCase):
    def test_whole_dollars_half_up(self):
        self.assertEqual(st.dollars(70.5), "$71")
        self.assertEqual(st.dollars(17.625), "$18")
        self.assertEqual(st.dollars(2161.9722), "$2,162")
        self.assertEqual(st.dollars(72), "$72")

    def test_negative_sign_before_the_dollar(self):
        self.assertEqual(st.dollars(-18), "−$18")

    def test_exact_keeps_the_ledger_scale_without_float_noise(self):
        self.assertEqual(st.exact(305.79359999999997), "$305.7936")
        self.assertEqual(st.exact(52.875), "$52.875")
        self.assertEqual(st.exact(18.0), "$18.00")
        self.assertEqual(st.exact(-13.5), "−$13.50")
        self.assertEqual(st.exact(2161.9722), "$2,161.9722")

    @unittest.skipUnless(HAS_DATA, NO_DATA)
    def test_money_tooltips_are_exact_dollars(self):
        # a tooltip is the ledger's amount, never a raw float like 305.79359999999997
        for name, story in st.stories().items():
            tips = re.findall(r"<title>([^<]*(?:credit to|take)[^<]*)</title>", st.draw(name, story))
            self.assertTrue(tips, name)
            for tip in tips:
                self.assertRegex(tip, r"[−]?\$[0-9,]+\.\d{2,4}$", tip)

    @unittest.skipUnless(HAS_DATA, NO_DATA)
    def test_first_day_legs_add_up_to_the_charge(self):
        # Rounded separately, 70.50 = 52.875 + 17.625 could show as 71 = 53 + 17; the take label must close the sum
        for name in ("story1-timeline", "story2-timeline"):
            svg = st.draw(name, st.stories()[name])
            credit = int(re.search(r">to [OP] \$([0-9,]+)<", svg).group(1))
            take = int(re.search(r">take \$([0-9,]+)<", svg).group(1))
            charges = [int(v) for v in re.findall(r'class="value"[^>]*>\$([0-9]+)<', svg)]
            self.assertIn(credit + take, charges, name)


@unittest.skipUnless(HAS_DATA, NO_DATA)
class Heatmap(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.svg = st.draw_heatmap()

    def test_every_server_hour_is_a_cell(self):
        self.assertEqual(self.svg.count('class="cell"'), 10 * 168)

    def test_no_over_capacity_callout(self):
        # Over-capacity hours are capped upstream (DQ2) and never billed: a workaround, not part of the story
        self.assertNotIn("overcap", self.svg.split("</style>")[1])
        self.assertNotIn("over capacity", self.svg)

    def test_rows_grouped_busy_shift_mixed_idle(self):
        # each lane reads S with its number as a subscript
        rows = re.findall(r'class="lane"[^>]*>S<tspan class="sub"[^>]*>(\d+)</tspan><', self.svg)
        self.assertEqual(rows, ["1", "2", "3", "8", "6", "7", "9", "10", "4", "5"])

    def test_first_column_is_monday_midnight(self):
        first = re.search(r'class="cell".*?<title>([^<]*)</title>', self.svg).group(1)
        self.assertIn("Mon 20 Apr 00:00", first)


if __name__ == "__main__":
    unittest.main()
