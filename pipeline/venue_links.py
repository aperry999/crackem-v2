"""Food menu and tap list links for the app's venue page, from the brewery's own website.

For each venue in daily/venue-websites.csv, robots.txt honoured, reads the home page and picks
  * taps: a link to what's on tap ("On tap", "Tap list", "Draft list", "Beer menu", "What's
    pouring", or a tap-list service such as Untappd, Taplist.io, BeerMenus, DigitalPour)
  * menu: a link to the food menu ("Food menu", "Kitchen", "Food", "Eat", else plain "Menu")
Writes daily/venue-links.json {venue_id: {"menu": url|null, "taps": url|null, "checked": date}}.
load_app_db.py copies them to venues.menu_url / venues.taps_url.

Usage: python3 venue_links.py <event-finder dir> [--only id,id]
"""
import argparse
import datetime as dt
import json
import os
import re
import sys
import urllib.parse
import urllib.request

from venue_hours import UA, allowed, read_csv

TAP_HOSTS = re.compile(r"untappd\.com/(v|venue|.*menu)|business\.untappd|taplist\.io|beermenus\.com|digitalpour\.com|taphunter", re.I)
TAP_TEXT = re.compile(r"on\s*tap|tap\s*-?\s*list|taplist|draft\s*list|drafts?\b|beer\s*menu|beer\s*list|what'?s\s*pouring|pouring\s*now|current\s*beers|tap\s*room\s*menu", re.I)
FOOD_TEXT = re.compile(r"food\s*menu|kitchen|\bfood\b|\beat\b|\bdining\b|\bbites\b|pizza\s*menu", re.I)
MENU_TEXT = re.compile(r"^\s*(our\s*)?menus?\s*$", re.I)
SKIP = re.compile(r"facebook|instagram|twitter|x\.com|tiktok|yelp|google\.|doordash|ubereats|grubhub|mailto:|tel:|javascript:|/shop\b|/store\b|/cart\b|merch|gift-?card", re.I)
BEERS_TEXT = re.compile(r"^\s*(our\s*)?beers?\s*$", re.I)   # "Beers" nav: the beer list, if nothing better


def get(url, limit=3_000_000):
    if not allowed(url):
        return None
    try:
        r = urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": UA}), timeout=20)
        return r.read(limit), r.geturl()
    except Exception:
        return None


def other_location(u, vid, avoid=frozenset()):
    """A page for a different location of the same brewery: /locations/lockport/... for
    nybp-orlando, or /minneola-brewery/... for crooked-can-winter-garden (avoid = words from
    the ids of other venues sharing this website)."""
    path = urllib.parse.urlparse(u).path.lower()
    m = re.search(r"/locations?/([a-z0-9-]+)", path)
    if m and not (set(m.group(1).split("-")) & set(vid.lower().split("-"))):
        return True
    m = re.search(r"/([a-z]+)-(brewery|taproom|tap-room|brewpub|location)\b", path)
    if m and m.group(1) not in vid.lower().split("-"):
        return True
    return any(re.search(rf"\b{re.escape(w)}\b", path.replace("-", " ").replace("/", " ")) for w in avoid)


def links(url, vid="", avoid=frozenset()):
    """(menu, taps) from the brewery's home page, or (None, None)."""
    from bs4 import BeautifulSoup
    got = get(url)
    if not got:
        return None, None
    html, final = got
    soup = BeautifulSoup(html.decode("utf-8", "replace"), "html.parser")
    taps = food = menu = beers = None
    home = urllib.parse.urlparse(final)
    for a in soup.find_all("a", href=True):
        href = a["href"].strip()
        if not href or href.startswith("#") or SKIP.search(href):
            continue
        u = urllib.parse.urljoin(final, href)
        p = urllib.parse.urlparse(u)
        if (p.netloc.removeprefix("www.") == home.netloc.removeprefix("www.") and p.path.strip("/") == home.path.strip("/")) \
                or other_location(u, vid, avoid):
            continue  # the home page itself, or another location's page
        text = " ".join(a.get_text(" ").split())
        hint = " ".join([text, a.get("title") or "", a.get("aria-label") or ""])
        path = urllib.parse.urlparse(u).path.replace("-", " ").replace("_", " ")
        if not taps and (TAP_HOSTS.search(u) or TAP_TEXT.search(hint) or TAP_TEXT.search(path)):
            taps = u
        elif not food and (FOOD_TEXT.search(hint) or re.search(r"food|kitchen", path, re.I)):
            food = u
        elif not menu and (MENU_TEXT.search(text) or re.search(r"/menus?/?$", u, re.I)):
            menu = u
        elif not beers and BEERS_TEXT.search(text):
            beers = u
    return food or menu, taps or beers


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("event_finder")
    ap.add_argument("--only", default="")
    a = ap.parse_args()
    d = os.path.join(a.event_finder, "daily")
    sites = {r["venue_id"]: r["url"] for r in read_csv(os.path.join(d, "venue-websites.csv")) if r.get("url")}
    only = {x for x in a.only.split(",") if x}
    out_path = os.path.join(d, "venue-links.json")
    out = json.load(open(out_path)) if os.path.exists(out_path) else {}
    today = dt.date.today().isoformat()
    for vid, url in sorted(sites.items()):
        if only and vid not in only:
            continue
        mine = set(vid.split("-"))
        avoid = frozenset(w for other, u in sites.items() if u == url and other != vid
                          for w in other.split("-") if w not in mine and len(w) > 3)
        menu, taps = links(url, vid, avoid)
        out[vid] = {"menu": menu, "taps": taps, "checked": today}
        print(f"{vid:32} menu={menu or '-'}  taps={taps or '-'}")
    json.dump(out, open(out_path, "w"), indent=1, sort_keys=True)
    print(f"{sum(1 for v in out.values() if v['menu'])} with a menu link, "
          f"{sum(1 for v in out.values() if v['taps'])} with a tap list, of {len(out)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
