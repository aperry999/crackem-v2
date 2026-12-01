"""Brewery logos for the app, from the brewery's own website.

For each active venue in the nightly cities with a website (daily/venue-websites.csv),
robots.txt honoured: schema.org "logo", then an <img> whose src/alt/class says "logo",
then apple-touch-icon. Instagram profile pictures are not used: Instagram's image CDN
disallows automated fetching in its robots.txt.
The image is squared onto a white background, resized to 256x256 PNG and uploaded to the
public Supabase Storage bucket "logos" as <venue_id>.png. The app loads
<SUPABASE_URL>/storage/v1/object/public/logos/<venue_id>.png and falls back to initials.

A brewery that claims its listing can replace its logo; this script never overwrites a file
whose name is in daily/venue-logos-locked.txt.

Usage: SUPABASE_URL=... SUPABASE_SERVICE_KEY=sb_secret_... \
       python3 venue_logos.py <event-finder dir> [--only id,id] [--force]
"""
import argparse
import io
import json
import os
import re
import sys
import urllib.parse
import urllib.request

from venue_hours import UA, allowed, read_csv

SIZE = 256


def get(url, limit=5_000_000):
    if not allowed(url):
        return None
    try:
        r = urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": UA}), timeout=20)
        return r.read(limit), r.geturl()
    except Exception:
        return None


def site_candidates(url):
    """Logo image URLs from the brewery's own home page, best first."""
    from bs4 import BeautifulSoup
    got = get(url)
    if not got:
        return []
    html, final = got
    soup = BeautifulSoup(html.decode("utf-8", "replace"), "html.parser")
    out = []
    for s in soup.find_all("script", type="application/ld+json"):
        for m in re.finditer(r'"logo"\s*:\s*(?:\{[^}]*?"url"\s*:\s*)?"([^"]+)"', s.string or ""):
            out.append(m.group(1))
    imgs = soup.find_all("img")
    for img in imgs:
        src = img.get("src") or img.get("data-src") or ""
        hint = " ".join([src, img.get("alt") or "", " ".join(img.get("class") or []), img.get("id") or ""])
        if re.search(r"logo", hint, re.I) and not re.search(r"sprite|footer-?logo|partner|sponsor|independent|craft-?brew|brewers-?assoc|ba-?seal|untappd|facebook|instagram|twitter|google|apple-pay|visa", hint, re.I):
            out.append(src)
    for link in soup.find_all("link", rel=True):
        if "apple-touch-icon" in " ".join(link["rel"]).lower() and link.get("href"):
            out.append(link["href"])
    seen, urls = set(), []
    for u in out:
        u = urllib.parse.urljoin(final, u.replace("\\/", "/"))
        if u not in seen and not u.startswith("data:"):
            seen.add(u)
            urls.append(u)
    # Versions made for dark backgrounds ("light", "white", "reversed") go last: the tile is white.
    def rank(u):
        if re.search(r"light-?bg|on-?light|for-?light", u, re.I):
            return 0
        return 2 if re.search(r"light|white|revers|knockout|dark-?bg", u, re.I) else 1
    return sorted(urls, key=rank)


def to_png(data):
    """Square, white-backed 256px PNG, or None if it isn't a usable image (SVG, tiny, broken)."""
    from PIL import Image
    if b"<svg" in data[:1000]:
        import subprocess
        try:
            data = subprocess.run(["convert", "-background", "none", "-density", "300", "svg:-", "png:-"],
                                  input=data, capture_output=True, timeout=30).stdout
        except Exception:
            return None
    try:
        im = Image.open(io.BytesIO(data))
        im.load()
    except Exception:
        return None
    if min(im.size) < 64:
        return None
    im = im.convert("RGBA")
    bbox = im.getbbox()
    if bbox:
        im = im.crop(bbox)
    # A white logo made for a dark header would vanish on white: give light logos a dark tile.
    alpha = im.getchannel("A")
    lum = im.convert("L")
    px = [l for l, a in zip(lum.tobytes(), alpha.tobytes()) if a > 128]
    light = bool(px) and min(alpha.tobytes()) < 128 and sum(px) / len(px) > 200
    bg = (31, 26, 20, 255) if light else (255, 255, 255, 255)
    side = max(im.size)
    pad = int(side * 0.08)
    canvas = Image.new("RGBA", (side + 2 * pad, side + 2 * pad), bg)
    canvas.paste(im, ((canvas.width - im.width) // 2, (canvas.height - im.height) // 2), im)
    canvas = canvas.convert("RGB").resize((SIZE, SIZE), Image.LANCZOS)
    buf = io.BytesIO()
    canvas.save(buf, "PNG", optimize=True)
    return buf.getvalue()


def storage(method, path, body=None, ctype="application/json", extra=None):
    url = os.environ["SUPABASE_URL"].rstrip("/") + "/storage/v1/" + path
    key = os.environ["SUPABASE_SERVICE_KEY"]
    h = {"apikey": key, "Content-Type": ctype, **(extra or {})}
    if not key.startswith("sb_"):
        h["Authorization"] = f"Bearer {key}"
    req = urllib.request.Request(url, data=body, method=method, headers=h)
    try:
        return urllib.request.urlopen(req, timeout=30).status
    except urllib.error.HTTPError as e:
        return e.code


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("event_finder")
    ap.add_argument("--only", default="")
    ap.add_argument("--force", action="store_true", help="replace logos already uploaded")
    a = ap.parse_args()
    d = os.path.join(a.event_finder, "daily")
    nightly = {m["market"].lower() for m in read_csv(os.path.join(d, "markets.csv")) if m.get("market")}
    venues = [r for r in read_csv(os.path.join(d, "registry-venues.csv"))
              if r["market"].lower() in nightly and (r.get("status") or "active").lower() == "active"]
    sites = {r["venue_id"]: r["url"] for r in read_csv(os.path.join(d, "venue-websites.csv")) if r.get("url")}
    locked_path = os.path.join(d, "venue-logos-locked.txt")
    locked = set(open(locked_path).read().split()) if os.path.exists(locked_path) else set()
    log_path = os.path.join(d, "venue-logos.json")
    log = json.load(open(log_path)) if os.path.exists(log_path) else {}
    only = set(filter(None, a.only.split(",")))

    storage("POST", "bucket", json.dumps({"id": "logos", "name": "logos", "public": True}).encode())
    stats = {"website": 0, "instagram": 0, "none": 0, "kept": 0}
    for v in venues:
        vid = v["venue_id"]
        if (only and vid not in only) or vid in locked or (vid in log and not a.force and not only):
            stats["kept"] += vid in log
            continue
        png, src = None, None
        url = sites.get(vid) or v.get("website")
        for c in (site_candidates(url) if url else []):
            got = get(c)
            png = to_png(got[0]) if got else None
            if png:
                src = ("website", c)
                break
        if not png:
            stats["none"] += 1
            print(f"{vid:36} no logo found", flush=True)
            continue
        code = storage("POST", f"object/logos/{vid}.png", png, "image/png",
                       {"x-upsert": "true", "cache-control": "86400"})
        if code in (200, 201):
            log[vid] = {"source": src[0], "from": src[1]}
            stats[src[0]] += 1
            print(f"{vid:36} {src[0]:9} {src[1][:80]}", flush=True)
        else:
            print(f"{vid:36} upload failed ({code})", flush=True)
    json.dump(log, open(log_path, "w"), indent=1, sort_keys=True)
    print(json.dumps(stats))


if __name__ == "__main__":
    sys.exit(main())
