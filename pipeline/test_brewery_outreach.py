import datetime as dt
import unittest

import brewery_outreach as bo


class Pending(unittest.TestCase):
    def setUp(self):
        old = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=8)).isoformat()
        new = dt.datetime.now(dt.timezone.utc).isoformat()
        self.patches = []
        rows = [
            {"venue_id": "a", "first_checkin_at": new, "venues": {"name": "Ale House", "town": "Orlando", "admin_email": "Info@ale.com"}},
            {"venue_id": "b", "first_checkin_at": new, "venues": {"name": "B", "town": None, "admin_email": None}},
            {"venue_id": "c", "first_checkin_at": old, "venues": {"name": "C", "town": None, "admin_email": None}},
            {"venue_id": "d", "first_checkin_at": new, "venues": {"name": "D", "town": None, "admin_email": "stop@d.com"}},
            {"venue_id": "e", "first_checkin_at": new, "venues": {"name": "E2", "town": None, "admin_email": "info@ale.com"}},
        ]

        def call(method, path, body=None):
            if method == "PATCH":
                self.patches.append((path.split("eq.")[1], body["skipped"]))
                return None
            if path.startswith("/venue_outreach?select=venue_id"):
                return rows
            if path.startswith("/email_optouts"):
                return [{"email": "STOP@d.com"}]
            return []
        bo.call = call

    def test_pending(self):
        out = bo.pending()
        self.assertEqual([d["venue_id"] for d in out], ["a"])
        self.assertEqual(out[0]["to"], "info@ale.com")
        self.assertIn("Ale House in Orlando", out[0]["body"])
        self.assertIn(bo.ADDRESS, out[0]["body"])
        self.assertIn("Reply STOP", out[0]["body"])
        self.assertEqual(sorted(self.patches), [("c", "no_email"), ("d", "opted_out"), ("e", "already_emailed")])


if __name__ == "__main__":
    unittest.main()
