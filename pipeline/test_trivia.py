import os
import tempfile
import unittest

import trivia


class ParseTest(unittest.TestCase):
    def test_keeps_live_and_retired_tidies_numbers(self):
        text = ("Week of,Category,Question,Correct answer,Wrong answer 1,Wrong answer 2,Wrong answer 3,Difficulty,Status,Notes\n"
                "2026-12-07,History,Year?,1776.0,1812,1492,1865,Easy,Live,\n"
                "12/7/2026,Beer,\"Say \"\"hi\"\"\",a,b,c,d,Easy,Retired,\n"
                "2026-12-07,Beer,Draft,a,b,c,d,Easy,Draft,\n"
                "2026-12-07,Beer,Dupe,a,A,c,d,Easy,Live,\n")
        with tempfile.NamedTemporaryFile("w", suffix=".csv", delete=False) as f:
            f.write(text)
        try:
            rows, problems, skipped = trivia.parse(f.name)
        finally:
            os.unlink(f.name)
        self.assertEqual([r["question"] for r in rows], ["Year?", 'Say "hi"'])
        self.assertEqual(rows[0]["correct"], "1776")
        self.assertEqual(rows[1]["week_of"], "2026-12-07")
        self.assertEqual(rows[1]["status"], "Retired")
        self.assertEqual(skipped, 1)
        self.assertEqual(problems, ["row 5: repeated answer"])


class ThemesTest(unittest.TestCase):
    def test_parses_and_flags_non_mondays(self):
        sent = {}
        trivia.rpc = lambda name, body: sent.update({name: body}) or {"loaded": len(body["p_rows"])}
        with tempfile.NamedTemporaryFile("w", suffix=".csv", delete=False) as f:
            f.write("Week of,Theme,Description\n1/4/2027,The Office,Dunder Mifflin week\n2027-01-05,Oops,\n,,\n2027-01-11,,\n")
        try:
            rc = trivia.load_themes(f.name)
        finally:
            os.unlink(f.name)
        self.assertEqual(rc, 2)
        self.assertEqual(sent["trivia_load_themes"]["p_rows"], [
            {"week_of": "2027-01-04", "theme": "The Office", "description": "Dunder Mifflin week"},
            {"week_of": "2027-01-11", "theme": "", "description": ""}])


class CheckTest(unittest.TestCase):
    def test_weeks_from_sunday_and_monday(self):
        import datetime as dt
        self.assertEqual(trivia.upcoming_weeks(dt.date(2026, 12, 6)), ["2026-12-07", "2026-12-14"])
        self.assertEqual(trivia.upcoming_weeks(dt.date(2026, 12, 7)), ["2026-12-14", "2026-12-21"])

    def test_low_mail(self):
        self.assertIsNone(trivia.low_mail({"2026-12-07": 60, "2026-12-14": 20}, 20))
        m = trivia.low_mail({"2026-12-07": 60, "2026-12-14": 0}, 20)
        self.assertIn("Week of Dec 14: 0 Live questions", m["text"])
        self.assertIn("won't open", m["text"])
        self.assertTrue(m["subject"].startswith("Trivia: 1 upcoming week under 20"))


if __name__ == "__main__":
    unittest.main()
