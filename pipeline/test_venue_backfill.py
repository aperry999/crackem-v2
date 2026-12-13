import types
import unittest
from unittest import mock

from bs4 import BeautifulSoup

import venue_backfill as vb

HOME = """<html><head><title>Sunny Pines Brewing</title></head><body>
<nav><a href="/visit">Visit us</a> <a href="/food-menu">Food</a> <a href="https://untappd.com/v/sunny-pines/1">On tap</a>
<a href="mailto:hello@sunnypines.beer">Email</a></nav>
<h1>Sunny Pines Brewing</h1><p>Small-batch beer in Ocala.</p>
<p>Family friendly! Kids welcome until 8pm.</p><p>Leashed dogs welcome on the patio.</p>
<p>Mon-Thu 3pm-10pm</p><p>Fri-Sat 12pm-12am</p><script>var x = 1;</script></body></html>"""


def answer(**kw):
    a = {"about_this_brewery": True, "closed_for_good": False, "status_evidence": "",
         "hours_found": True, "hours_evidence": "Mon-Thu 3pm-10pm",
         **{d: [] for d in vb.DAYS}, "kids_until": "", "fit_evidence": "",
         **{k: "unknown" for k in vb.FIT_KEYS}}
    a.update(mon=[{"open": "15:00", "close": "22:00"}], fri=[{"open": "12:00", "close": "00:00"}])
    a.update(kw)
    return a


def client_returning(ans):
    msg = types.SimpleNamespace(content=[types.SimpleNamespace(type="text", text=__import__("json").dumps(ans))],
                                usage=types.SimpleNamespace(input_tokens=1000, output_tokens=200))
    return types.SimpleNamespace(messages=types.SimpleNamespace(create=lambda **kw: msg))


VENUE = {"id": "ov-1", "name": "Sunny Pines Brewing", "address": "1 Main St, Ocala", "website": "sunnypines.beer",
         "site_check": None, "siblings": []}


class Pieces(unittest.TestCase):
    def test_keep_lines_picks_hours_fit_and_head(self):
        t = vb.keep_lines(BeautifulSoup(HOME, "html.parser"))
        self.assertIn("Mon-Thu 3pm-10pm", t)
        self.assertIn("dogs welcome on the patio", t)
        self.assertIn("Sunny Pines Brewing", t)
        self.assertNotIn("var x", t)

    def test_parked(self):
        self.assertTrue(vb.parked("https://ycbc.com", "https://forsale.godaddy.com/forsale/ycbc.com", ""))
        self.assertTrue(vb.parked("https://a.com", "https://a.com/", "<h1>This domain is for sale</h1>"))
        self.assertIsNone(vb.parked("https://a.com", "https://www.a.com/home", HOME))
        self.assertIsNone(vb.parked("https://a.com", "https://a.squarespace.com/", HOME))

    def test_hours_and_fit(self):
        a = answer(kids="welcome", kids_until="20:00", dogs="patio_only", kitchen="maybe", wine="yes")
        self.assertEqual(vb.valid_hours(a), {"mon": [["15:00", "22:00"]], "fri": [["12:00", "00:00"]]})
        self.assertEqual(vb.fit_of(a), {"kids": {"value": "welcome", "source": "website", "until": "20:00"},
                                        "dogs": {"value": "patio_only", "source": "website"},
                                        "wine": {"value": "yes", "source": "website"}})
        self.assertIsNone(vb.valid_hours(answer(hours_found=False)))
        self.assertIsNone(vb.valid_hours(answer(mon=[{"open": "3pm", "close": "10pm"}], fri=[])))

    def test_instagram_of(self):
        page = BeautifulSoup("""
            <a href="https://www.instagram.com/p/Cx12ab/">a post</a>
            <a href="https://instagram.com/squarespace">built with</a>
            <a href="https://www.instagram.com/SunnyPinesBrewing/">IG</a>
            <a href="https://instagram.com/sunnypinesbrewing?igsh=abc">footer</a>
            <a href="https://www.instagram.com/oldfriendsbar/">friends</a>""", "html.parser")
        self.assertEqual(vb.instagram_of(page), "sunnypinesbrewing")
        self.assertIsNone(vb.instagram_of(BeautifulSoup('<a href="https://instagram.com/reel/x/">r</a>', "html.parser")))
        self.assertIsNone(vb.instagram_of(BeautifulSoup(HOME, "html.parser")))

    def test_normalize(self):
        self.assertEqual(vb.normalize(" sunnypines.beer "), "https://sunnypines.beer")
        self.assertEqual(vb.normalize("http://a.com"), "http://a.com")


class Visit(unittest.TestCase):
    def run_visit(self, pages, ans, venue=VENUE):
        def fake_fetch(url, limit=3_000_000):
            for k, v in pages.items():
                if url.rstrip("/").endswith(k):
                    return v if isinstance(v, tuple) else (v, url, None)
            return None, None, "HTTP 404"
        with mock.patch.object(vb, "fetch", fake_fetch), \
                mock.patch("venue_links.soup_of", lambda u: (None, None)), \
                mock.patch("venue_links.allowed", lambda u: True):
            usage = {"in": 0, "out": 0}
            row = vb.read_venue(venue, client_returning(ans), logos=False, usage=usage)
        return row, usage

    def test_full_visit(self):
        row, usage = self.run_visit({"sunnypines.beer": HOME, "/visit": '<p>Sun 12pm-8pm</p>'
                                     '<a href="https://instagram.com/sunnypines.beer/">IG</a>'},
                                    answer(dogs="patio_only"))
        self.assertEqual(row["instagram"], "sunnypines.beer")
        self.assertEqual(row["check"]["instagram"], "sunnypines.beer")
        self.assertTrue(row["reachable"])
        self.assertEqual(row["hours"]["mon"], [["15:00", "22:00"]])
        self.assertEqual(row["fit"], {"dogs": {"value": "patio_only", "source": "website"}})
        self.assertEqual(row["taps"], "https://untappd.com/v/sunny-pines/1")
        self.assertEqual(row["menu"], "https://sunnypines.beer/food-menu")
        self.assertEqual(row["email"], "hello@sunnypines.beer")
        self.assertEqual(row["flags"], [])
        self.assertEqual(usage, {"in": 1000, "out": 200})

    def test_closed_flag(self):
        row, _ = self.run_visit({"sunnypines.beer": HOME},
                                answer(closed_for_good=True, status_evidence="We closed our doors for good on May 1."))
        self.assertEqual(row["flags"][0]["kind"], "closed")
        self.assertIn("closed our doors", row["flags"][0]["detail"])

    def test_parked_flag_skips_claude(self):
        pages = {"sunnypines.beer": ("<p>buy this domain</p>", "https://www.hugedomains.com/domain_profile.cfm?d=sunnypines.beer", None)}
        row, usage = self.run_visit(pages, answer())
        self.assertEqual(row["flags"][0]["kind"], "parked_domain")
        self.assertNotIn("hours", row)
        self.assertEqual(usage["in"], 0)

    def test_unreachable_flagged_on_second_miss(self):
        row, _ = self.run_visit({}, answer())
        self.assertFalse(row["reachable"])
        self.assertEqual(row["flags"], [])
        self.assertEqual(row["check"]["fails"], 1)
        row, _ = self.run_visit({}, answer(), dict(VENUE, site_check={"fails": 1}))
        self.assertEqual(row["flags"][0]["kind"], "unreachable")

    def test_dead_address_flagged_on_first_miss(self):
        dead = (None, None, "[Errno -2] Name or service not known")
        with mock.patch.object(vb, "_fetch", lambda u, limit: dead):
            row, _ = self.run_visit({"sunnypines.beer": dead}, answer())
        self.assertFalse(row["reachable"])
        self.assertEqual(row["flags"][0]["kind"], "unreachable")
        self.assertIn("no longer exists", row["flags"][0]["detail"])

    def test_http_only_name_error_is_not_dead(self):
        # the cloud proxy turns a plain http:// failure into a name error; https answers "refused"
        dead = (None, None, "[Errno -2] Name or service not known")
        with mock.patch.object(vb, "_fetch", lambda u, limit: (None, None, "[Errno 111] Connection refused")):
            row, _ = self.run_visit({"sunnypines.beer": dead}, answer())
        self.assertEqual(row["flags"], [])
        self.assertIn("refused", row["check"]["error"])

    def test_dead_bare_domain_tries_www(self):
        dead = (None, None, "[Errno -2] Name or service not known")
        www = lambda u, limit: (HOME, u, None) if "//www." in u else dead
        with mock.patch.object(vb, "_fetch", www):
            row, _ = self.run_visit({"sunnypines.beer": dead}, answer())
        self.assertTrue(row["reachable"])
        self.assertEqual(row["flags"], [])

class Catchup(unittest.TestCase):
    def test_instagram_catchup(self):
        calls = []

        def fake_rpc(name, body):
            calls.append((name, body))
            return [{"id": "ov-1", "url": "https://a.beer/"}, {"id": "ov-2", "url": "https://b.beer/"}] \
                if name == "backfill_ig_batch" else 2
        pages = {"https://a.beer/": '<a href="https://www.instagram.com/abeer/">IG</a>', "https://b.beer/": "<p>no links</p>"}
        with mock.patch.object(vb, "rpc", fake_rpc), \
                mock.patch.object(vb, "fetch", lambda u, limit=0: (pages[u], u, None)):
            self.assertEqual(vb.instagram_catchup(10, workers=2), (2, 1))
        self.assertEqual(calls[0], ("backfill_ig_batch", {"p_limit": 10}))
        self.assertEqual(sorted(calls[1][1]["p_rows"], key=lambda r: r["id"]),
                         [{"id": "ov-1", "instagram": "abeer"}, {"id": "ov-2", "instagram": None}])


if __name__ == "__main__":
    unittest.main()
