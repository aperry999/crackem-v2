"""Places Add a brewery can find that aren't Crackem venues yet (Aubrey, Dec 29: 99 Bottles).

Reads the newest Overture release's US places (public S3, anonymous, like overture_breweries.py)
and keeps bars, plus restaurants and stores whose name says beer (99 Bottles is filed as a
restaurant). Loads them into place_candidates, which only Add a brewery's search reads: they
never show on Near me or the map until someone picks one and confirms it. Breweries and
anything already a venue are skipped.

Monthly, after overture_breweries.py. About 10 minutes.

Usage: SUPABASE_URL=... SUPABASE_SERVICE_KEY=... python3 overture_candidates.py [--dry-run] [--from raw.json]
"""
import argparse
import json
import os
import re
import sys
import time
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from overture_breweries import RELEASES, instagram, market_for, rpc  # noqa: E402

KEEP = {"bar", "alcoholic_beverage_venue", "brewery"}
# Filed under something else, kept only when the name says beer.
SOFT = {"restaurant", "food_and_beverage_store", "casual_eatery", "convenience_store", "shopping", None}
BEER = re.compile(r"\b(beer|beers|brew ?pub|brewing|brewery|brewhouse|tap ?room|tap ?house|taps|ale ?house|"
                  r"bottle ?shop|growlers?|bottles)\b", re.I)
SCAN = (r"(?i)\b(beer|beers|brew ?pub|brewing|brewery|brewhouse|tap ?room|tap ?house|taps|ale ?house|"
        r"bottle ?shop|growlers?|bottles)\b")
BATCH = 2000


def fetch():
    import pyarrow.compute as pc
    import pyarrow.dataset as ds
    import pyarrow.fs as fs
    u = urllib.parse.urlparse(os.environ.get("HTTPS_PROXY") or os.environ.get("https_proxy") or "")
    kw = {"proxy_options": {"scheme": "http", "host": u.hostname, "port": u.port}} if u.hostname else {}
    s3 = fs.S3FileSystem(anonymous=True, region="us-west-2", **kw)
    release = max(i.path for i in s3.get_file_info(fs.FileSelector(RELEASES)))
    flt = ((pc.field("bbox", "xmin") > -180) & (pc.field("bbox", "xmax") < -60)
           & (pc.field("bbox", "ymin") > 17) & (pc.field("bbox", "ymax") < 72)
           & (pc.field("basic_category").isin(sorted(KEEP))
              | pc.match_substring_regex(pc.field("names", "primary"), SCAN)))
    cols = ["id", "names", "basic_category", "websites", "socials", "addresses", "bbox", "operating_status", "confidence"]
    rows = []
    files = [i.path for i in s3.get_file_info(fs.FileSelector(release + "/theme=places/type=place"))]
    for n, f in enumerate(files, 1):
        for attempt in range(3):
            try:
                t = ds.dataset(f, filesystem=s3, format="parquet").to_table(filter=flt, columns=cols)
                break
            except Exception:
                if attempt == 2:
                    raise
                time.sleep(5)
        rows += t.to_pylist()
        print(f"  {n}/{len(files)} files, {len(rows)} read", flush=True)
    return release.rsplit("/", 1)[-1], rows


def display_name(full):
    """'99 Bottles | Craft Beer Bar • Wine Bar' -> '99 Bottles'. Search still uses the full name."""
    first = re.split(r"\s+[|•·]\s+", full, maxsplit=1)[0].strip()
    return first if len(first) >= 2 else full


def clean(rows):
    out, seen = [], set()
    for r in rows:
        a = (r.get("addresses") or [{}])[0] or {}
        if (a.get("country") or "").upper() != "US":
            continue
        full = ((r.get("names") or {}).get("primary") or "").strip()
        cat = r.get("basic_category")
        if (not full or r.get("operating_status") == "permanently_closed" or (r.get("confidence") or 0) < 0.6
                or not (cat in KEEP or (cat in SOFT and BEER.search(full)))):
            continue
        vid = "ov-" + re.sub(r"[^0-9a-f]", "", r["id"].lower())[:16]
        if vid in seen:
            continue
        seen.add(vid)
        lat, lon = r["bbox"]["ymin"], r["bbox"]["xmin"]
        state = (a.get("region") or "").upper().replace("US-", "")
        street, town = a.get("freeform") or "", a.get("locality") or ""
        out.append({
            "id": vid, "overture_id": r["id"], "name": display_name(full), "full_name": full, "category": cat,
            "address": ", ".join(x for x in (street, town) if x), "town": town,
            "state": state if re.fullmatch(r"[A-Z]{2}", state) else "",
            "website": (r.get("websites") or [""])[0] or "", "instagram": instagram(r.get("socials")),
            "lat": lat, "lon": lon, "market_id": market_for(state, lon),
        })
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--from", dest="src", default="", help="a saved {release, rows} JSON instead of reading S3")
    a = ap.parse_args()
    if a.src:
        d = json.load(open(a.src))
        release, rows = d["release"], d["rows"]
    else:
        release, rows = fetch()
    places = clean(rows)
    print(f"release {release}: {len(places)} places kept of {len(rows)} read")
    if a.dry_run:
        return 0
    url, key = os.environ["SUPABASE_URL"], os.environ["SUPABASE_SERVICE_KEY"]
    loaded = 0
    for i in range(0, len(places), BATCH):
        for attempt in range(3):
            try:
                loaded += rpc(url, key, "load_place_candidates", {"p_rows": places[i:i + BATCH], "p_release": release}) or 0
                break
            except Exception:
                if attempt == 2:
                    raise
                time.sleep(5)
    print("loaded", loaded, json.dumps(rpc(url, key, "finish_place_candidates", {"p_release": release})))
    return 0


if __name__ == "__main__":
    sys.exit(main())
