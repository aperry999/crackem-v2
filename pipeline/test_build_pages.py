import unittest

from build_pages import to_build


class ToBuild(unittest.TestCase):
    def test_picks_new_and_revisited(self):
        rows = [
            {"venue_id": "a", "built_at": None, "last_checkin_at": "2026-12-01T00:00:00+00:00"},
            {"venue_id": "b", "built_at": "2026-10-01T00:00:00+00:00", "last_checkin_at": "2026-12-01T00:00:00+00:00"},
            {"venue_id": "c", "built_at": "2026-10-01T00:00:00+00:00", "last_checkin_at": "2026-09-01T00:00:00+00:00"},
            {"venue_id": "d", "built_at": None, "last_checkin_at": None},
        ]
        self.assertEqual(to_build(rows, 20), ["a", "b", "d"])
        self.assertEqual(to_build(rows, 1), ["a"])


if __name__ == "__main__":
    unittest.main()
