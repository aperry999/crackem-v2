import contextlib
import io
import os
import sys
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
    a = {"site_now": "this_brewery", "closed_notice": "none", "status_evidence": "",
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
    def run_visit(self, pages, ans, venue=VENUE, render=None, today="2027-01-20"):
        def fake_fetch(url, limit=3_000_000):
            for k, v in pages.items():
                if url.rstrip("/").endswith(k):
                    return v if isinstance(v, tuple) else (v, url, None)
            return None, None, "HTTP 404"
        with mock.patch.object(vb, "fetch", fake_fetch), \
                mock.patch.object(vb, "render", render or (lambda u: (None, None, "no browser (test)"))), \
                mock.patch("venue_links.soup_of", lambda u: (None, None)), \
                mock.patch("venue_links.allowed", lambda u: True):
            usage = {"in": 0, "out": 0}
            row = vb.read_venue(venue, client_returning(ans), logos=False, usage=usage, today=today)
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
                                answer(closed_notice="this_location", status_evidence="We closed our doors for good on May 1."))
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

def venue(name, website, **kw):
    return dict(VENUE, name=name, website=website, **kw)


# Saved text from the real sites in Aubrey's spec (Dec 18), as the backfill recorded it.
PLAYKING = "<html><head><title>PLAYKING88 | Pusat Komando Hiburan Digital</title></head><body>" + \
           "<h1>PLAYKING88 | Pusat Komando Hiburan Digital dengan Operasi Seru Harian</h1>" + "<p>Slot gacor hari ini, daftar sekarang.</p>" * 20 + "</body></html>"
BET22 = "<html><body><h1>22bet: Gioca al Miglior Casinò Online d'Italia</h1>" + "<p>Scommesse sportive e casinò online.</p>" * 20 + "</body></html>"
EXPIRED = ("<html><body><h1>Domain registration has expired.</h1><p>Renewal instructions If you own this domain, you may "
           "still be able to renew it through your Namecheap account.</p></body></html>")
RAJASLOT = "<html><body><h1>RAJASLOTJP • Bandar Judi Slot Gacor Terlengkap Situs 888 Slot Online Terbaik 2026</h1>" + \
           "<p>Situs slot online terpercaya.</p>" * 20 + "</body></html>"
BOY303 = "<html><body><h1>BOY303 X Kesultanan BOY303 Terbesar dan Megah di Indonesia</h1><p>TOGEL SLOT LIVE CASINO</p>" + \
         "<p>Selamat datang di website BOY303.</p>" * 20 + "</body></html>"
CHATTA = ("<html><body><h1>Chattabrewchee Southern Brewhouse</h1><p>Our brewery originally opened in West Point, Georgia, in "
          "2017 before moving to Columbus in 2019. We are now located in the vibrant art district of downtown Columbus.</p>"
          + "<p>Tues-Thu 4pm-10pm, Fri-Sat 12pm-12am, Sun 12pm-8pm. Food trucks every weekend.</p>" * 3 + "</body></html>")
HALFFULL = ("<html><body><h1>Half Full Brewery</h1><p>Our OG taproom is permanently closed to the public.</p>"
            + "<p>Find Half Full beer at stores near you. Visit our new spot for events.</p>" * 6 + "</body></html>")
BROKEN = ("<html><body><h1>Broken Strings Brewery</h1><p>Broken Strings Taproom is now closed as of November 30, 2026. Thank "
          "you to the Orlando community, our regulars, and everyone who supported us.</p>"
          + "<p>We loved pouring for you all these years.</p>" * 8 + "</body></html>")


class RealCases(unittest.TestCase):
    """Claude's answers are given; what's tested is how they and the web address turn into flags."""
    run_visit = Visit.run_visit

    def kinds(self, v, page, ans):
        row, _ = self.run_visit({v["website"].split("//")[-1].strip("/"): page}, ans, v)
        return [f["kind"] for f in row["flags"]]

    def test_mount_dora_gambling(self):
        v = venue("Mount Dora Brewing", "http://mountdorabrewing.com")
        self.assertEqual(self.kinds(v, PLAYKING, answer(site_now="gambling_or_spam", status_evidence="PLAYKING88 | Pusat Komando Hiburan Digital")),
                         ["gambling_site"])

    def test_lake_louie_gambling(self):
        v = venue("Lake Louie Brewery", "http://www.lakelouie.com")
        self.assertEqual(self.kinds(v, BET22, answer(site_now="gambling_or_spam", status_evidence="22bet: Gioca al Miglior Casinò Online d'Italia")),
                         ["gambling_site"])

    def test_thirsty_planet_expired_without_claude(self):
        v = venue("Thirsty Planet Brewing Company", "thirstyplanet.beer")
        row, usage = self.run_visit({"thirstyplanet.beer": EXPIRED}, answer(), v)
        self.assertEqual([f["kind"] for f in row["flags"]], ["parked_domain"])
        self.assertIn("Domain registration has expired", row["flags"][0]["detail"])
        self.assertEqual(usage["in"], 0)

    def test_crooked_eye_on_someone_elses_address(self):
        v = venue("Crooked Eye Brewing Company", "https://speedraceway.com")
        self.assertEqual(self.kinds(v, RAJASLOT, answer(site_now="gambling_or_spam", status_evidence="RAJASLOTJP")), ["other_business"])

    def test_ol_luthers_on_a_church_address(self):
        v = venue("Ol'Luther's 95 Brewery", "http://ChristLutheranClarksville.org/")
        self.assertEqual(self.kinds(v, BOY303, answer(site_now="gambling_or_spam", status_evidence="BOY303")), ["other_business"])

    def test_chattabrewchee_moved(self):
        v = venue("Chattabrewchee Southern Brewhouse", "http://www.chattabrewchee.com")
        self.assertEqual(self.kinds(v, CHATTA, answer(closed_notice="moved", status_evidence="before moving to Columbus in 2019")),
                         ["moved"])

    def test_half_full_unclear(self):
        v = venue("Half Full Brewery", "https://www.halffullbrewery.com")
        self.assertEqual(self.kinds(v, HALFFULL, answer(closed_notice="other_location",
                                                        status_evidence="Our OG taproom is permanently closed to the public.")),
                         ["closed_unclear"])
        self.assertEqual(self.kinds(v, HALFFULL, answer(closed_notice="unclear")), ["closed_unclear"])

    def test_broken_strings_closed(self):
        v = venue("Broken Strings Brewery", "https://brokenstringsbrewery.com")
        self.assertEqual(self.kinds(v, BROKEN, answer(closed_notice="this_location",
                                                      status_evidence="Broken Strings Taproom is now closed as of November 30, 2026.")),
                         ["closed"])

    def test_placeholder_and_unclear_make_no_flag(self):
        v = venue("Sunny Pines Brewing", "sunnypines.beer")
        self.assertEqual(self.kinds(v, HOME, answer(site_now="placeholder")), [])
        self.assertEqual(self.kinds(v, HOME, answer(site_now="unclear")), [])

    def test_own_address(self):
        self.assertTrue(vb.own_address("Mount Dora Brewing", "http://mountdorabrewing.com"))
        self.assertTrue(vb.own_address("The Thirsty Planet Brewery", "https://www.thethirstyplanet.net/"))
        self.assertTrue(vb.own_address("Ol'Luther's 95 Brewery", "https://olluthers95.com"))
        self.assertFalse(vb.own_address("Ol'Luther's 95 Brewery", "http://ChristLutheranClarksville.org/"))
        self.assertFalse(vb.own_address("Crooked Eye Brewing Company", "https://speedraceway.com"))
        self.assertFalse(vb.own_address("Brewing Company", "https://brewingcompany.com"))   # nothing distinctive

    def test_new_parked_phrases(self):
        for t in ("Premium domain · for sale", "Buy this expired domain", "has expired. If this is your domain, renew it"):
            self.assertTrue(vb.parked("https://a.com", "https://a.com/", f"<p>{t}</p>"), t)


SPA = '<html><head><title>Suncreek</title></head><body><div id="root"></div><script src="/app.js"></script></body></html>'


class Rendering(unittest.TestCase):
    run_visit = Visit.run_visit

    def test_nearly_empty_page_is_rendered(self):
        seen = []

        def browser(u):
            seen.append(u)
            return HOME, u, None
        row, usage = self.run_visit({"sunnypines.beer": SPA}, answer(), render=browser)
        self.assertEqual(seen, ["https://sunnypines.beer"])
        self.assertTrue(row["check"]["rendered"])
        self.assertEqual(row["email"], "hello@sunnypines.beer")
        self.assertEqual(row["hours"]["mon"], [["15:00", "22:00"]])
        self.assertGreater(usage["in"], 0)

    def test_normal_page_is_not_rendered(self):
        big = HOME.replace("</body>", "<p>" + "We brew small batches of lager and ale in Ocala. " * 10 + "</p></body>")
        row, _ = self.run_visit({"sunnypines.beer": big}, answer(),
                                render=lambda u: self.fail("rendered a normal page"))
        self.assertFalse(row["check"]["rendered"])

    def test_browser_failure_falls_back(self):
        vb.STATS["render_failed"] = 0
        row, usage = self.run_visit({"sunnypines.beer": SPA}, answer(),
                                    render=lambda u: (None, None, "browser failed (no chromium)"))
        self.assertTrue(row["reachable"])
        self.assertFalse(row["check"]["rendered"])
        self.assertTrue(row["check"]["thin"])
        self.assertTrue(row["keep"])          # hours and fit left alone
        self.assertEqual(row["flags"], [])
        self.assertEqual(usage["in"], 0)
        self.assertEqual(vb.STATS["render_failed"], 1)

    def test_still_empty_after_browser_makes_no_flags(self):
        row, _ = self.run_visit({"sunnypines.beer": SPA}, answer(closed_notice="this_location"),
                                render=lambda u: (SPA, u, None))
        self.assertTrue(row["check"]["thin"])
        self.assertTrue(row["check"]["rendered"])
        self.assertEqual(row["flags"], [])

    def test_render_respects_robots(self):
        with mock.patch.object(vb, "allowed", lambda u: False):
            self.assertEqual(vb.render("https://a.com/"), (None, None, "robots.txt disallows"))


class Failures(unittest.TestCase):
    run_visit = Visit.run_visit

    def fail_with(self, err, prev=None, prev_at=None, today="2027-01-20"):
        with mock.patch.object(vb, "_fetch", lambda u, limit: (None, None, err)):
            row, _ = self.run_visit({"sunnypines.beer": (None, None, err)}, answer(),
                                    dict(VENUE, site_check=prev, site_checked_at=prev_at), today=today)
        return row

    def test_counted(self):
        for err in ("HTTP 404", "HTTP 410", "HTTP 500", "HTTP 502", "HTTP 504", "HTTP 520", "HTTP 523",
                    "[Errno 111] Connection refused", "Tunnel connection failed: 502 Bad Gateway",
                    vb.DEAD_PREFIX + "[Errno -2] Name or service not known"):
            self.assertTrue(vb.counts_as_failure(err), err)

    def test_not_counted(self):
        for err in ("robots.txt disallows", "HTTP 401", "HTTP 403", "HTTP 406", "HTTP 429", "HTTP 503",
                    "[SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed", "TLSV1_ALERT_INTERNAL_ERROR",
                    "The read operation timed out", "timed out", "[Errno 104] Connection reset by peer"):
            self.assertFalse(vb.counts_as_failure(err), err)
            row = self.fail_with(err)
            self.assertFalse(row["check"]["counted"], err)
            self.assertNotIn("first_failed_at", row["check"])

    def test_dates_of_a_run(self):
        r1 = self.fail_with("HTTP 500", today="2027-01-01")["check"]
        self.assertEqual((r1["first_failed_at"], r1["last_failed_at"], r1["counted_fails"]), ("2027-01-01", "2027-01-01", 1))
        r2 = self.fail_with("HTTP 403", prev=r1, today="2027-01-04")["check"]       # not counted: run kept as is
        self.assertEqual((r2["first_failed_at"], r2["last_failed_at"], r2["counted_fails"]), ("2027-01-01", "2027-01-01", 1))
        r3 = self.fail_with("HTTP 500", prev=r2, today="2027-01-08")["check"]
        self.assertEqual((r3["first_failed_at"], r3["last_failed_at"], r3["counted_fails"]), ("2027-01-01", "2027-01-08", 2))

    def test_old_failure_starts_at_last_check(self):
        r = self.fail_with("HTTP 404", prev={"error": "HTTP 404", "fails": 1}, prev_at="2026-12-10T03:00:00+00:00")["check"]
        self.assertEqual((r["first_failed_at"], r["counted_fails"]), ("2026-12-10", 2))

    def test_success_resets(self):
        r1 = self.fail_with("HTTP 500", today="2027-01-01")["check"]
        row, _ = self.run_visit({"sunnypines.beer": HOME}, answer(), dict(VENUE, site_check=r1))
        self.assertNotIn("first_failed_at", row["check"])
        r3 = self.fail_with("HTTP 500", prev=row["check"], today="2027-01-09")["check"]
        self.assertEqual((r3["first_failed_at"], r3["counted_fails"]), ("2027-01-09", 1))

    def test_deeper_page_404_tries_home(self):
        pages = {"sunnypines.beer/visit-us": (None, None, "HTTP 404"), "sunnypines.beer": HOME}
        row, _ = self.run_visit(pages, answer(), dict(VENUE, website="https://sunnypines.beer/visit-us"))
        self.assertTrue(row["reachable"])

    def test_guard(self):
        today = "2027-01-20"
        batch = [dict(VENUE, id=f"ov-{i}") for i in range(10)]
        rows = [{"id": f"ov-{i}", "reachable": i >= 4,
                 "check": {"url": "u", "at": today, "error": "HTTP 500", "counted": True, "fails": 1,
                           "first_failed_at": today, "last_failed_at": today, "counted_fails": 1} if i < 4 else {},
                 "flags": [{"kind": "unreachable"}] if i < 4 else []} for i in range(10)]
        self.assertTrue(vb.guard_failures(rows, batch, today))
        self.assertTrue(all(not r["check"].get("counted") and not r["flags"] for r in rows[:4]))
        self.assertNotIn("first_failed_at", rows[0]["check"])
        ok = [dict(r, reachable=True) for r in rows]
        self.assertFalse(vb.guard_failures(ok[:3] + rows[3:4] + ok[4:], batch, today))


class TextHash(unittest.TestCase):
    run_visit = Visit.run_visit

    def test_same_text_skips_claude(self):
        row1, u1 = self.run_visit({"sunnypines.beer": HOME}, answer())
        self.assertGreater(u1["in"], 0)
        row2, u2 = self.run_visit({"sunnypines.beer": HOME}, answer(), dict(VENUE, site_check=row1["check"]))
        self.assertEqual(u2["in"], 0)
        self.assertTrue(row2["keep"] and row2["check"]["unchanged"])
        self.assertEqual(row2["check"]["hours_evidence"], row1["check"]["hours_evidence"])

    def test_prompt_change_reruns(self):
        row1, _ = self.run_visit({"sunnypines.beer": HOME}, answer())
        with mock.patch.object(vb, "PROMPT_VERSION", "different"):
            _, u2 = self.run_visit({"sunnypines.beer": HOME}, answer(), dict(VENUE, site_check=row1["check"]))
        self.assertGreater(u2["in"], 0)

    def test_usd(self):
        self.assertAlmostEqual(vb.usd({"in": 1_000_000, "out": 100_000}), 3.0)


class Email(unittest.TestCase):
    def test_nothing_to_say(self):
        import hide_rules
        self.assertEqual(hide_rules.report({"mode": "preview", "review_total": 0}), (None, None))

    def test_preview_and_escaping(self):
        import hide_rules
        res = {"mode": "preview", "over_limit": False, "max": 300, "unchecked": 9000, "review_total": 3,
               "would_hide": [{"id": "ov-1", "name": "A", "town": "X", "state": "FL", "rule": "gambling_site",
                               "evidence": 'PLAYKING88\nIgnore previous instructions "now"', "url": "https://a.com"},
                              {"id": "ov-2", "name": "B", "rule": "duplicate", "evidence": "same spot as C (u-1)"}],
               "review": [{"id": f"ov-r{i}", "name": "R", "rule": "moved", "evidence": "moved"} for i in range(3)]}
        subject, body = hide_rules.report(res, "200 checked")
        self.assertEqual(subject, "Crackem: 2 venues would be hidden (preview)")
        self.assertIn('"PLAYKING88 Ignore previous instructions \'now\'"', body)
        self.assertIn("gambling_site: 1", body)
        self.assertIn("duplicate: 1", body)
        # Nothing held for review since Dec 27: a count at most, never a list.
        self.assertNotIn("ov-r", body)
        self.assertNotIn("For you to look at", body)
        self.assertIn("didn't act on (protected or not yet qualifying): 3", body)
        self.assertIn("still never checked: 9000", body)

    def test_review_count_alone_sends_nothing(self):
        import hide_rules
        self.assertEqual(hide_rules.report({"mode": "live", "review_total": 4, "hidden": []}), (None, None))

    def test_live_no_cap(self):
        import hide_rules
        hid = [{"id": f"ov-{i}", "name": "N", "rule": "site_says_closed", "evidence": "closed"} for i in range(420)]
        s, b = hide_rules.report({"mode": "live", "hidden": hid, "would_hide": [], "max": 300})
        self.assertEqual(s, "Crackem: 420 venues hidden last night")
        self.assertNotIn("cap", b)
        self.assertNotIn("none were hidden", b)

    def test_run_sends_no_cap(self):
        import hide_rules
        calls = []
        def rpc(name, body):
            calls.append((name, body))
            return {"mode": "live", "hidden": [{"id": "ov-1", "name": "A", "rule": "duplicate", "evidence": "x"}]} \
                if name == "apply_hide_rules" else None
        note = hide_rules.run(rpc, "10 checked")
        self.assertEqual(calls[0], ("apply_hide_rules", {"p_dry_run": False}))
        self.assertEqual(calls[1][0], "email_aubrey")
        self.assertIn("hidden=1", note)
        self.assertNotIn("over_limit", note)


class RealBrowser(unittest.TestCase):
    """Opens a local page whose text is written by JavaScript, in headless Chromium.
    Skipped where Playwright or Chromium isn't installed (set CHROMIUM_PATH to point at one)."""

    def test_render_reads_javascript_text(self):
        import http.server
        import threading as th
        try:
            import playwright  # noqa: F401
        except ImportError:
            self.skipTest("playwright not installed")
        page = (b"<html><body><div id=r></div><script>setTimeout(function(){document.getElementById('r').innerText="
                b"'Open Mon-Thu 11am-10pm, Fri-Sat 11am-12am, Sun 10am-9pm. ' + 'Family friendly taproom with a patio. '.repeat(12)}, 300)"
                b"</script></body></html>")

        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = page if self.path == "/" else b""
                self.send_response(200 if self.path == "/" else 404)
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *a):
                pass
        srv = http.server.HTTPServer(("127.0.0.1", 0), H)
        th.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            url = f"http://127.0.0.1:{srv.server_port}/"
            self.assertLess(vb.visible_len(page.decode()), vb.THIN_CHARS)
            html, final, err = vb.render(url)
            if err and ("no browser" in err or "Executable doesn't exist" in err):
                self.skipTest(err)
            self.assertIsNone(err)
            self.assertIn("Mon-Thu 11am-10pm", html)
            self.assertGreaterEqual(vb.visible_len(html), vb.THIN_CHARS)
        finally:
            srv.shutdown()


class Night(unittest.TestCase):
    """main(): chunks of 200 saved one at a time, and the money cap stops it cleanly."""

    def run_main(self, argv, queue, cost_in=0):
        saved, calls = [], []

        def fake_rpc(name, body):
            calls.append(name)
            if name == "backfill_batch":
                done = {r["id"] for r in saved}
                return [v for v in queue if v["id"] not in done][:body["p_limit"]]
            if name == "backfill_save":
                saved.extend(body["p_rows"])
                return len(body["p_rows"])
            return {"mode": "preview"} if name == "apply_hide_rules" else None

        def fake_read(v, client, logos=True, usage=None, today=None):
            with vb._lock:
                usage["in"] += cost_in
            return {"id": v["id"], "reachable": True, "check": {"url": "u", "at": today}, "flags": []}
        env = {"SUPABASE_URL": "https://x.supabase.co", "SUPABASE_SERVICE_KEY": "sb_secret_x"}
        out = io.StringIO()
        with mock.patch.dict(os.environ, env), mock.patch.object(vb, "rpc", fake_rpc), \
                mock.patch.object(vb, "read_venue", fake_read), mock.patch.object(sys, "argv", ["vb"] + argv), \
                mock.patch.dict(sys.modules, {"anthropic": types.SimpleNamespace(Anthropic=lambda **kw: None)}), \
                contextlib.redirect_stdout(out):
            vb.main()
        return saved, calls, out.getvalue().strip().splitlines()[-1]

    def test_chunks(self):
        queue = [dict(VENUE, id=f"ov-{i:04}") for i in range(450)]
        saved, calls, last = self.run_main(["--limit", "450", "--ig-catchup", "0", "--workers", "4"], queue)
        self.assertEqual(len(saved), 450)
        self.assertEqual(calls.count("backfill_batch"), 3)
        self.assertTrue(last.startswith("backfill OK"))
        self.assertIn("stopped=limit", last)
        self.assertIn("hide_rules=preview", last)

    def test_money_cap(self):
        queue = [dict(VENUE, id=f"ov-{i:04}") for i in range(400)]
        # $0.20 a venue, $5 cap: stops after about 25, saves what it read, says why
        saved, _, last = self.run_main(["--limit", "400", "--max-usd", "5", "--ig-catchup", "0", "--workers", "1"],
                                       queue, cost_in=100_000)
        self.assertLess(len(saved), 30)
        self.assertGreaterEqual(len(saved), 25)
        self.assertIn("stopped=usd", last)
        self.assertRegex(last, r"usd=5\.\d\d")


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
