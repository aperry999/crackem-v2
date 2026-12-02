import unittest

import community_digest as cd


class Digest(unittest.TestCase):
    def test_build(self):
        v = {"name": "Toll Road", "town": "Orlando", "market_id": "orlando", "status": "active"}
        reports = [
            {"id": 1, "venue_id": "tr", "kind": "hours_wrong", "value": None, "note": "Closes at 9 Sundays", "outcome": "digest", "created_at": "x", "venues": v},
            {"id": 2, "venue_id": "tr", "kind": "dogs", "value": "patio_only", "note": None, "outcome": "applied", "created_at": "x", "venues": v},
            {"id": 3, "venue_id": "old", "kind": "closed", "value": None, "note": None, "outcome": "hidden", "created_at": "x", "venues": {**v, "name": "Old Brew"}},
        ]
        added = [{"id": "u-1", "name": "New Brew", "town": "Oviedo", "address": "1 Main St", "market_id": "orlando", "website": None, "status": "active", "created_at": "x"}]
        cd.call = lambda m, p, b=None: reports if p.startswith("/venue_reports") else added
        text, rids, vids = cd.build()
        self.assertTrue(text.startswith("Crackem community: 2 to check, 1 brewery added"))
        self.assertIn('"Closes at 9 Sundays"', text)
        self.assertIn("HIDDEN as closed: Old Brew", text)
        self.assertIn("Add it to the registry sheet.", text)
        self.assertIn("Dogs: Toll Road (Orlando, orlando, id tr): patio only (now shown", text)
        self.assertEqual((rids, vids), ([1, 2, 3], ["u-1"]))

    def test_empty(self):
        cd.call = lambda m, p, b=None: []
        self.assertEqual(cd.build(), (None, [], []))


if __name__ == "__main__":
    unittest.main()
