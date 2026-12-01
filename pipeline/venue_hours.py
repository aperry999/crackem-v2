"""Nightly hours reader: each brewery's own posted hours, from its website or Instagram bio.

Hours rule (Aubrey, 2026-11-24): never from Google. Connected/Listed venues get hours only
from what the brewery itself publishes; Verified venues set their own in the app and the
loader never overwrites those.

For each active venue in daily/venue-websites.csv (and every venue with an Instagram handle):
  1. Website: honour robots.txt, fetch the home page plus up to 4 same-site pages whose
     link looks like hours/visit/contact/location. Pull schema.org openingHours JSON-LD and
     the visible lines that mention days or times.
  2. Instagram: the bio from Business Discovery (IG_TOKEN), the account the newsletter uses.
  3. Claude reads that text for this one location and returns its weekly hours, or nothing
     when the text doesn't state them. Text that hasn't changed since last night is not
     sent again (daily/venue-hours-cache.json), so a normal night costs a few cents.

Writes daily/venue-hours.json:
  {venue_id: {"hours": {"mon": [["16:00","23:00"]], ...}, "source": "website"|"instagram",
              "evidence": "...", "url": "...", "checked": "YYYY-MM-DD"}}
The loader (load_app_db.py) turns that into venues.hours / hours_source.

Usage:
  CRACKEM_ANTHROPIC_KEY=... IG_TOKEN=... python3 venue_hours.py <event-finder dir> [--only id,id] [--force]
"""
import argparse
import csv
import datetime as dt
import hashlib
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import urllib.robotparser

UA = "Mozilla/5.0 (compatible; CrackemBot/1.0; +https://crackem.beer)"
DAYS = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
MODEL = "claude-opus-5-5"
IG_ACCOUNT = "17841410511957406"
DAYWORD = re.compile(r"\b(mon|tue|wed|thu|fri|sat|sun)(day|s|\.)?\b|\bdaily\b|\bevery ?day\b|\bhours\b|\bopen\b", re.I)
TIME = re.compile(r"\b\d{1,2}(:\d\d)?\s*(am|pm|a\.m\.|p\.m\.)|\bnoon\b|\bmidnight\b", re.I)
LINK = re.compile(r"hour|visit|contact|location|about|info|taproom|find-us|plan", re.I)
HHMM = r"^([01]\d|2[0-3]):[0-5]\d$"

SCHEMA = {
    "type": "object",
    "properties": {
        "found": {"type": "boolean", "description": "true only if the text states this location's regular weekly hours"},
        "source": {"type": "string", "enum": ["website", "instagram", "none"]},
        "evidence": {"type": "string", "description": "the exact words the hours came from, under 300 characters"},
        **{d: {"type": "array", "items": {
            "type": "object",
            "properties": {"open": {"type": "string"}, "close": {"type": "string"}},
            "required": ["open", "close"], "additionalProperties": False}} for d in DAYS},
    },
    "required": ["found", "source", "evidence", *DAYS],
    "additionalProperties": False,
}

PROMPT = """You read a brewery's own posted opening hours so an app can say whether it's open right now.

Location: {name}{address}
Other locations that share this website or account: {siblings}

Below is text from the brewery's website and its Instagram bio. Find the regular weekly hours for THIS location only.

Rules:
- Use only hours the text actually states. Never guess, and never fill a day the text doesn't cover. If the text gives no regular weekly hours for this location (or you can't tell which location the hours belong to), return found=false and empty days.
- Times are 24-hour "HH:MM". Closing at midnight is "00:00"; closing after midnight stays as written (e.g. "01:00"). "Noon" is "12:00".
- A day listed as closed, or not listed at all when other days are, gets an empty list.
- Kitchen, happy-hour, brunch or holiday hours are not opening hours; ignore them unless they are the only taproom hours.
- If the website and Instagram disagree, prefer the website. source says which one the hours came from.
- evidence is the exact words you used.

<website url="{url}">
{site}
</website>

<instagram handle="{handle}">
{bio}
</instagram>"""


def read_csv(path):
    return list(csv.DictReader(open(path, newline="", encoding="utf-8"))) if os.path.exists(path) else []


_robots = {}


def allowed(url):
    p = urllib.parse.urlparse(url)
    base = f"{p.scheme}://{p.netloc}"
    if base not in _robots:
        rp = urllib.robotparser.RobotFileParser()
        try:
            req = urllib.request.Request(base + "/robots.txt", headers={"User-Agent": UA})
            rp.parse(urllib.request.urlopen(req, timeout=15).read().decode("utf-8", "replace").splitlines())
        except urllib.error.HTTPError as e:
            rp.allow_all = e.code in (404, 410)   # no robots.txt = allowed; 401/403 = stay out
            rp.disallow_all = not rp.allow_all
        except Exception:
            rp.allow_all = True                   # unreachable robots.txt; the page fetch decides
        _robots[base] = rp
    return _robots[base].can_fetch("CrackemBot", url)


def fetch(url):
    if not allowed(url):
        return None, "robots.txt disallows"
    try:
        r = urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": UA}), timeout=20)
        return r.read(3_000_000).decode("utf-8", "replace"), r.geturl()
    except Exception as e:
        return None, str(e)[:80]


def page_text(html):
    """schema.org hours plus the visible lines that mention days or times."""
    from bs4 import BeautifulSoup
    soup = BeautifulSoup(html, "html.parser")
    ld = []
    for s in soup.find_all("script", type="application/ld+json"):
        t = s.string or ""
        if "openingHours" in t:
            ld.append(re.sub(r"\s+", " ", t)[:3000])
    for s in soup(["script", "style", "noscript", "svg"]):
        s.decompose()
    lines = [re.sub(r"\s+", " ", l).strip() for l in soup.get_text("\n").splitlines()]
    lines = [l for l in lines if l]
    keep = set()
    for i, l in enumerate(lines):
        if DAYWORD.search(l) or TIME.search(l):
            keep.update(range(max(0, i - 2), min(len(lines), i + 3)))
    picked = "\n".join(lines[i] for i in sorted(keep))[:6000]
    return ("schema.org: " + "\n".join(ld) + "\n" if ld else "") + picked, soup


def site_text(url):
    html, final = fetch(url)
    if html is None:
        return None, final
    text, soup = page_text(html)
    host = urllib.parse.urlparse(final).netloc
    seen, extra = {final.rstrip("/")}, []
    for a in soup.find_all("a", href=True):
        u = urllib.parse.urljoin(final, a["href"]).split("#")[0].rstrip("/")
        if urllib.parse.urlparse(u).netloc == host and u not in seen and LINK.search(u + " " + a.get_text()):
            seen.add(u)
            extra.append(u)
    for u in extra[:4]:
        h, _ = fetch(u)
        if h:
            t, _ = page_text(h)
            if t:
                text += f"\n--- {u}\n{t}"
    return text[:14000], final


def ig_bio(handle):
    if not handle or not os.environ.get("IG_TOKEN"):
        return ""
    u = f"https://graph.facebook.com/v26.0/{IG_ACCOUNT}?" + urllib.parse.urlencode(
        {"fields": f"business_discovery.username({handle}){{biography,website}}",
         "access_token": os.environ["IG_TOKEN"]})
    try:
        bd = json.load(urllib.request.urlopen(u, timeout=30))["business_discovery"]
        return (bd.get("biography") or "").strip()
    except Exception:
        return ""


def valid(out):
    """Keep only well-formed slots; reject an answer with no open day."""
    hours = {}
    for d in DAYS:
        slots = [[s["open"], s["close"]] for s in out.get(d) or []
                 if re.match(HHMM, s.get("open", "")) and re.match(HHMM, s.get("close", ""))
                 and s["open"] != s["close"]]
        if slots:
            hours[d] = slots
    return hours if out.get("found") and hours else None


def extract(client, venue, siblings, url, site, handle, bio):
    msg = client.messages.create(
        model=MODEL,
        max_tokens=4000,
        output_config={"effort": "low", "format": {"type": "json_schema", "schema": SCHEMA}},
        messages=[{"role": "user", "content": PROMPT.format(
            name=venue["venue_name"],
            address=f" ({venue['address']})" if venue.get("address") else "",
            siblings=", ".join(siblings) or "none",
            url=url or "", site=site or "(no website text)",
            handle=handle or "", bio=bio or "(no bio)")}],
    )
    return json.loads(next(b.text for b in msg.content if b.type == "text"))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("event_finder")
    ap.add_argument("--only", default="")
    ap.add_argument("--force", action="store_true", help="re-read even if the text is unchanged")
    a = ap.parse_args()
    d = os.path.join(a.event_finder, "daily")
    nightly = {m["market"].lower() for m in read_csv(os.path.join(d, "markets.csv")) if m.get("market")}
    venues = [r for r in read_csv(os.path.join(d, "registry-venues.csv"))
              if r["market"].lower() in nightly and (r.get("status") or "active").lower() == "active"]
    sites = {r["venue_id"]: r["url"] for r in read_csv(os.path.join(d, "venue-websites.csv")) if r.get("url")}
    only = set(filter(None, a.only.split(",")))
    out_path, cache_path = os.path.join(d, "venue-hours.json"), os.path.join(d, "venue-hours-cache.json")
    result = json.load(open(out_path)) if os.path.exists(out_path) else {}
    cache = json.load(open(cache_path)) if os.path.exists(cache_path) else {}

    import anthropic
    client = anthropic.Anthropic(api_key=os.environ.get("CRACKEM_ANTHROPIC_KEY") or os.environ.get("ANTHROPIC_API_KEY"))
    today = dt.date.today().isoformat()
    site_cache, bio_cache, stats = {}, {}, {"website": 0, "instagram": 0, "none": 0, "unchanged": 0, "errors": 0}
    for v in venues:
        vid = v["venue_id"]
        if only and vid not in only:
            continue
        url = sites.get(vid) or v.get("website") or ""
        handle = (v.get("instagram_handle") or "").lstrip("@").lower()
        if url and url not in site_cache:
            site_cache[url] = site_text(url)
        site, note = site_cache.get(url, (None, "no website on file"))
        if handle not in bio_cache:
            bio_cache[handle] = ig_bio(handle)
        bio = bio_cache[handle]
        if not site and not bio:
            print(f"{vid:28} nothing to read ({note})", flush=True)
            stats["none"] += 1
            continue
        siblings = [s["venue_name"] for s in venues if s["venue_id"] != vid and (
            (url and sites.get(s["venue_id"]) == url) or (handle and (s.get("instagram_handle") or "").lower() == handle))]
        key = hashlib.sha256(json.dumps([PROMPT, v["venue_name"], siblings, site, bio]).encode()).hexdigest()
        # Unchanged text: skip, unless the saved result doesn't match what we found last time.
        prev = cache.get(vid, {})
        if not a.force and prev.get("key") == key and prev.get("found") == (vid in result):
            stats["unchanged"] += 1
            if vid in result:
                result[vid]["checked"] = today
            continue
        try:
            ans = extract(client, v, siblings, url, site, handle, bio)
        except Exception as e:
            print(f"{vid:28} Claude error: {str(e)[:120]}", flush=True)
            stats["errors"] += 1
            continue
        hours = valid(ans)
        cache[vid] = {"key": key, "found": bool(hours)}
        if hours:
            src = ans["source"] if ans["source"] in ("website", "instagram") else "website"
            result[vid] = {"hours": hours, "source": src, "evidence": ans["evidence"][:300],
                           "url": url if src == "website" else f"https://instagram.com/{handle}", "checked": today}
            stats[src] += 1
            print(f"{vid:28} {src:9} {json.dumps(hours)[:110]}", flush=True)
        elif site is None and url and vid in result:
            cache.pop(vid, None)    # site unreachable tonight: keep last good hours, retry tomorrow
            print(f"{vid:28} site unreachable ({note}); kept hours from {result[vid]['checked']}", flush=True)
        else:
            result.pop(vid, None)   # hours no longer posted: unknown beats stale
            stats["none"] += 1
            print(f"{vid:28} not posted", flush=True)
        time.sleep(0.5)
    json.dump(result, open(out_path, "w"), indent=1, sort_keys=True)
    json.dump(cache, open(cache_path, "w"), indent=1, sort_keys=True)
    print(json.dumps(stats))


if __name__ == "__main__":
    sys.exit(main())
