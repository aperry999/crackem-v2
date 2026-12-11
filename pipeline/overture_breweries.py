"""Every US brewery from Overture Maps, loaded into the app as Listed venues (ids 'ov-…').

Reads the newest Overture release's places (public S3, anonymous), keeps places whose
category is brewery or brewpub in the US, drops closed-chain look-alikes (homebrew supply,
tours, kombucha, big chains), and loads them with the upsert_overture_venues RPC, which skips
any brewery already in a nightly city's registry. Names, pins, addresses, websites and
Instagram handles are Overture's open data. No hours or events: those come later, from the
brewery's own website and Instagram, once someone checks in (build_pages.py).

Monthly is enough (Overture publishes monthly). About 5 minutes.

Usage: SUPABASE_URL=... SUPABASE_SERVICE_KEY=sb_secret_... python3 overture_breweries.py [--dry-run] [--out file.json]
"""
import argparse
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request

RELEASES = "overturemaps-us-west-2/release"
CATS = ["brewery", "brewpub"]
DROP = re.compile(r"kombucha|\bmead|cider|fest\b|festival|tours?\b|cruise|supply|supplies|homebrew|"
                  r"distribution|distributing|production|offices|warehouse|coffee|\bdeli\b|pedal|bike|"
                  r"architect|attorney|pllc|anheuser|budweiser|miller ?coors|molson", re.I)
CHAINS = re.compile(r"bj'?s restaurant|bj'?s brewhouse|yard house|world of beer|old chicago|rock bottom|"
                    r"gordon biersch|miller'?s ale house|hooters|buffalo wild wings|twin peaks|tilted kilt|"
                    r"granite city|iron hill|ram restaurant|big river grille", re.I)

# State -> time-zone market. Split states use their larger zone; Indiana/Kentucky/Tennessee
# etc. are corrected by longitude below.
TZ = {
    "us-eastern": "CT DE DC FL GA ME MD MA NH NJ NY NC OH PA RI SC VT VA WV MI IN KY TN",
    "us-central": "AL AR IL IA LA MN MS MO OK WI TX KS NE SD ND",
    "us-mountain": "CO MT NM UT WY ID",
    "us-arizona": "AZ",
    "us-pacific": "CA NV OR WA",
    "us-alaska": "AK",
    "us-hawaii": "HI",
}
STATE_TZ = {s: m for m, states in TZ.items() for s in states.split()}


def market_for(state, lon):
    m = STATE_TZ.get((state or "").upper())
    if m == "us-eastern" and state in ("KY", "TN", "IN") and lon < -86.5:
        return "us-central"
    if m == "us-eastern" and state == "FL" and lon < -85.0:
        return "us-central"          # Panhandle west of the Apalachicola
    if m == "us-central" and state == "TX" and lon < -104.5:
        return "us-mountain"         # El Paso
    if m == "us-central" and state in ("KS", "NE", "SD", "ND") and lon < -101.0:
        return "us-mountain"
    if m is None:
        # No state: guess from longitude.
        return ("us-eastern" if lon > -87 else "us-central" if lon > -102 else
                "us-mountain" if lon > -114.5 else "us-pacific")
    return m


def instagram(socials):
    for s in socials or []:
        m = re.search(r"instagram\.com/([A-Za-z0-9_.]+)", s or "")
        if m and m.group(1).lower() not in ("p", "explore", "accounts"):
            return m.group(1).lower()
    return ""


def fetch():
    import pyarrow.compute as pc
    import pyarrow.dataset as ds
    import pyarrow.fs as fs
    u = urllib.parse.urlparse(os.environ.get("HTTPS_PROXY") or os.environ.get("https_proxy") or "")
    kw = {"proxy_options": {"scheme": "http", "host": u.hostname, "port": u.port}} if u.hostname else {}
    s3 = fs.S3FileSystem(anonymous=True, region="us-west-2", **kw)
    release = max(i.path for i in s3.get_file_info(fs.FileSelector(RELEASES)))
    flt = (pc.field("basic_category").isin(CATS)
           & (pc.field("bbox", "xmin") > -180) & (pc.field("bbox", "xmax") < -60)
           & (pc.field("bbox", "ymin") > 17) & (pc.field("bbox", "ymax") < 72))
    cols = ["id", "names", "basic_category", "websites", "socials", "addresses", "bbox", "operating_status", "brand"]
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
        print(f"  {n}/{len(files)} files, {len(rows)} candidates", flush=True)
    return release.rsplit("/", 1)[-1], rows


def clean(rows):
    out, seen = [], set()
    for r in rows:
        a = (r["addresses"] or [{}])[0] or {}
        if (a.get("country") or "").upper() != "US":
            continue
        name = ((r["names"] or {}).get("primary") or "").strip()
        brand = ((r["brand"] or {}).get("names") or {}).get("primary") or ""
        if not name or DROP.search(name) or CHAINS.search(name) or CHAINS.search(brand):
            continue
        lat, lon = r["bbox"]["ymin"], r["bbox"]["xmin"]
        vid = "ov-" + re.sub(r"[^0-9a-f]", "", r["id"].lower())[:16]
        if vid in seen:
            continue
        seen.add(vid)
        state = (a.get("region") or "").upper().replace("US-", "")
        street = a.get("freeform") or ""
        town = a.get("locality") or ""
        out.append({
            "id": vid, "overture_id": r["id"], "name": name,
            "address": ", ".join(x for x in (street, town) if x),
            "town": town, "website": (r["websites"] or [""])[0] or "",
            "instagram": instagram(r["socials"]), "lat": lat, "lon": lon,
            "market_id": market_for(state, lon),
            "closed": r["operating_status"] in ("permanently_closed", "temporarily_closed"),
            "state": state if re.fullmatch(r"[A-Z]{2}", state) else "",
        })
    return out


CITY_RADIUS_MI = 50


def miles(a, b, c, d):
    import math
    p = math.pi / 180
    return 3958.8 * 2 * math.asin(math.sqrt(math.sin((c - a) * p / 2) ** 2
                                            + math.cos(a * p) * math.cos(c * p) * math.sin((d - b) * p / 2) ** 2))


def city_centers(path):
    """Nightly cities (event-finder daily/markets.csv). Their registry is the only venue list
    there, so Overture breweries within 50 miles stay hidden (status 'city_guide'), except ones
    staff added or switched on in the app (added_by set), e.g. Hourglass District in Orlando."""
    import csv
    if not os.path.exists(path):
        return []
    return [(float(r["center_lat"]), float(r["center_lon"])) for r in csv.DictReader(open(path)) if r.get("center_lat")]


def rpc(url, key, name, body):
    req = urllib.request.Request(url.rstrip("/") + f"/rest/v1/rpc/{name}", method="POST",
                                 data=json.dumps(body).encode(),
                                 headers={"apikey": key, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=120) as r:
        return json.loads(r.read() or "null")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--out", default="")
    ap.add_argument("--markets", default="/mnt/project-files/event-finder/daily/markets.csv")
    a = ap.parse_args()
    release, raw = fetch()
    venues = clean(raw)
    print(f"Overture {release}: {len(venues)} US breweries "
          f"({sum(v['closed'] for v in venues)} closed, {sum(bool(v['website']) for v in venues)} with a website, "
          f"{sum(bool(v['instagram']) for v in venues)} with Instagram)")
    if a.out:
        json.dump(venues, open(a.out, "w"))
    if a.dry_run:
        return 0
    url, key = os.environ.get("SUPABASE_URL"), os.environ.get("SUPABASE_SERVICE_KEY")
    if not url or not key:
        print("SUPABASE_URL and SUPABASE_SERVICE_KEY must be set", file=sys.stderr)
        return 2
    centers = city_centers(a.markets)
    in_city = [v["id"] for v in venues if any(miles(v["lat"], v["lon"], la, lo) < CITY_RADIUS_MI for la, lo in centers)]
    loaded = 0
    for i in range(0, len(venues), 500):
        loaded += rpc(url, key, "upsert_overture_venues", {"p_rows": venues[i:i + 500]}) or 0
    for i in range(0, len(in_city), 100):
        req = urllib.request.Request(
            url.rstrip("/") + f"/rest/v1/venues?id=in.({','.join(in_city[i:i + 100])})&added_by=is.null", method="PATCH",
            data=json.dumps({"status": "city_guide"}).encode(),
            headers={"apikey": key, "Content-Type": "application/json", "Prefer": "return=minimal"})
        urllib.request.urlopen(req, timeout=60)
    print(f"loaded {loaded} (the rest are already in a nightly city's registry); "
          f"{len(in_city)} inside a city guide's 50 miles kept hidden")
    return 0


if __name__ == "__main__":
    sys.exit(main())
