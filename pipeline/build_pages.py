"""Build the app page of a brewery someone checked into outside the nightly cities.

A confirmed check-in at an Overture brewery ('ov-…') queues it in venue_page_requests.
Each night this reads up to --limit queued breweries (most check-ins first, then oldest),
never built or last built 30+ days ago, and from the brewery's own website and Instagram bio:
  * hours (same reader and rules as venue_hours.py; never Google; brewery-set hours kept)
  * logo (venue_logos.py rules, uploaded to the public "logos" bucket)
  * food menu and tap list links (venue_links.py)
  * the email the brewery publishes on its website (admin email, for the first-check-in note)
and writes them straight to the venue. Nothing is added to the registry sheet and no events
are pulled, so the nightly Instagram budget (~280 accounts) only spends one Business Discovery
call per brewery here, and --limit caps that.

Usage: SUPABASE_URL=... SUPABASE_SERVICE_KEY=... CRACKEM_ANTHROPIC_KEY=... IG_TOKEN=...
       python3 build_pages.py [--limit 20] [--only ov-…,ov-…]
"""
import argparse
import datetime as dt
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

from venue_hours import IG_ACCOUNT, extract, site_text, valid
from venue_links import read_site
from venue_logos import get, site_candidates, storage, to_png


class Rest:
    def __init__(self):
        self.base = os.environ["SUPABASE_URL"].rstrip("/") + "/rest/v1"
        self.key = os.environ["SUPABASE_SERVICE_KEY"]

    def call(self, method, path, body=None):
        h = {"apikey": self.key, "Content-Type": "application/json", "Prefer": "return=minimal"}
        if not self.key.startswith("sb_"):
            h["Authorization"] = "Bearer " + self.key
        req = urllib.request.Request(self.base + path, method=method, headers=h,
                                     data=json.dumps(body).encode() if body is not None else None)
        with urllib.request.urlopen(req, timeout=60) as r:
            txt = r.read().decode()
            return json.loads(txt) if txt else None


def ig_profile(handle):
    """(bio, website) from Instagram Business Discovery, or ("", "")."""
    if not handle or not os.environ.get("IG_TOKEN"):
        return "", ""
    u = f"https://graph.facebook.com/v26.0/{IG_ACCOUNT}?" + urllib.parse.urlencode(
        {"fields": f"business_discovery.username({handle}){{biography,website}}",
         "access_token": os.environ["IG_TOKEN"]})
    try:
        bd = json.load(urllib.request.urlopen(u, timeout=30))["business_discovery"]
        return (bd.get("biography") or "").strip(), (bd.get("website") or "").strip()
    except Exception:
        return "", ""


def logo(vid, url):
    for c in site_candidates(url) if url else []:
        got = get(c)
        png = to_png(got[0]) if got else None
        if png:
            code = storage("POST", f"object/logos/{vid}.png", png, "image/png",
                           {"x-upsert": "true", "cache-control": "86400"})
            return code in (200, 201)
    return False


def to_build(rows, limit):
    """Never built, or built over 30 days ago and checked into since (rows arrive pre-filtered
    to those two cases, in priority order)."""
    when = lambda t: dt.datetime.fromisoformat(t) if t else None
    out = [r["venue_id"] for r in rows
           if not r.get("built_at") or (r.get("last_checkin_at") and when(r["last_checkin_at"]) > when(r["built_at"]))]
    return out[:limit]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--limit", type=int, default=20, help="breweries per night (each costs one Instagram call)")
    ap.add_argument("--only", default="")
    a = ap.parse_args()
    db = Rest()
    if a.only:
        ids = [x for x in a.only.split(",") if x]
    else:
        stale = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=30)).isoformat()
        # PostgREST can't compare two columns, so "checked into again since the last build"
        # is filtered here.
        q = db.call("GET", "/venue_page_requests?select=venue_id,built_at,last_checkin_at"
                    f"&or=(built_at.is.null,built_at.lt.{urllib.parse.quote(stale)})"
                    "&order=checkins.desc,first_checkin_at.asc") or []
        ids = to_build(q, a.limit)
    if not ids:
        print("no pages to build")
        return 0
    cols = "id,name,address,website,instagram_handle,hours_source"
    try:   # admin_email arrives with migration 20261204000000
        venues = db.call("GET", f"/venues?select={cols},admin_email&id=in.({','.join(ids)})") or []
        emails = True
    except urllib.error.HTTPError:
        venues = db.call("GET", f"/venues?select={cols}&id=in.({','.join(ids)})") or []
        emails = False

    import anthropic
    client = anthropic.Anthropic(api_key=os.environ.get("CRACKEM_ANTHROPIC_KEY") or os.environ.get("ANTHROPIC_API_KEY"))
    storage("POST", "bucket", json.dumps({"id": "logos", "name": "logos", "public": True}).encode())
    now = dt.datetime.now(dt.timezone.utc).isoformat()
    for v in venues:
        vid, handle = v["id"], (v.get("instagram_handle") or "").lstrip("@").lower()
        bio, ig_site = ig_profile(handle)
        url = v.get("website") or ig_site
        site, _ = site_text(url) if url else (None, "no website")
        found, patch = [], {}
        if url and not v.get("website"):
            patch["website"] = url
        if (site or bio) and v.get("hours_source") not in ("brewery", "crackem"):
            try:
                ans = extract(client, {"venue_name": v["name"], "address": v.get("address")}, [], url, site, handle, bio)
                hours = valid(ans)
                if hours:
                    patch["hours"] = hours
                    patch["hours_source"] = ans["source"] if ans["source"] in ("website", "instagram") else "website"
                    found.append("hours")
            except Exception as e:
                print(f"{vid}: Claude error {str(e)[:100]}", flush=True)
        if url:
            r = read_site(url, vid)
            menu, taps = r["menu"], r["taps"]
            if emails and r["email"] and not v.get("admin_email"):
                patch["admin_email"], patch["admin_email_source"] = r["email"], r["email_source"]
                found.append("email")
            if menu:
                patch["menu_url"] = menu
                found.append("menu")
            if taps:
                patch["taps_url"] = taps
                found.append("taps")
            if logo(vid, url):
                found.append("logo")
        if patch:
            db.call("PATCH", f"/venues?id=eq.{vid}", patch)
        db.call("PATCH", f"/venue_page_requests?venue_id=eq.{vid}", {"built_at": now, "found": found})
        print(f"{vid:20} {v['name'][:34]:34} {', '.join(found) or 'nothing found'}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
