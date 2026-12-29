import unittest

import overture_candidates as oc


def place(name, cat, status="open", conf=0.95, country="US", pid="0d8719df-bd52-4b4e-a641-2ad5ed107ee4"):
    return {"id": pid, "names": {"primary": name}, "basic_category": cat, "operating_status": status, "confidence": conf,
            "websites": None, "socials": ["https://www.instagram.com/ninetynine/"],
            "addresses": [{"country": country, "region": "FL", "locality": "Sarasota", "freeform": "1445 2nd St"}],
            "bbox": {"xmin": -82.54, "ymin": 27.34}}


class Clean(unittest.TestCase):
    def test_99_bottles(self):
        [p] = oc.clean([place("99 Bottles | Craft Beer Bar • Wine Bar", "restaurant")])
        self.assertEqual(p["name"], "99 Bottles")
        self.assertEqual(p["full_name"], "99 Bottles | Craft Beer Bar • Wine Bar")
        self.assertEqual((p["id"], p["address"], p["state"], p["instagram"]),
                         ("ov-0d8719dfbd524b4e", "1445 2nd St, Sarasota", "FL", "ninetynine"))

    def test_what_is_kept(self):
        keep = [place("The Hourglass", "bar"), place("Hop Shop Taproom", "food_and_beverage_store")]
        drop = [place("Luigi's Pizza", "restaurant"), place("Closed Bar", "bar", status="permanently_closed"),
                place("Maybe Bar", "bar", conf=0.4), place("Bar Uno", "bar", country="MX"), place("", "bar")]
        for i, p in enumerate(keep + drop):
            p["id"] = f"{i:08x}-0000-0000-0000-000000000000"
        self.assertEqual([p["name"] for p in oc.clean(keep + drop)], ["The Hourglass", "Hop Shop Taproom"])


if __name__ == "__main__":
    unittest.main()
