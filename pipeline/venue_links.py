"""Food menu and tap list links for the app's venue page, from the brewery's own website.

For each venue in daily/venue-websites.csv, robots.txt honoured, reads the home page and picks
  * taps: a link to what's on tap ("On tap", "Tap list", "Draft list", "Beer menu", "What's
    pouring", or a tap-list service such as Untappd, Taplist.io, BeerMenus, DigitalPour)
  * menu: a link to the food menu ("Food menu", "Kitchen", "Food", "Eat", else plain "Menu")
  * email: the address the brewery publishes on its home or contact page (mailto: links and
    plain text), for the first-check-in note. Its own domain and info@/hello@-style addresses
    first; never jobs@/press@ etc. Nothing is taken from a site that says not to harvest or
    send unsolicited email.
Writes daily/venue-links.json {venue_id: {"menu", "taps", "email", "email_source", "checked"}}.
load_app_db.py copies them to venues.menu_url / taps_url / admin_email.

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
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,24}")
# Sites that ask not to be emailed: "do not harvest", "no unsolicited email", "not consent to ...".
NO_HARVEST = re.compile(r"(do\s*not|don'?t|no|not\s+be)\s+(harvest|collect)\w*[^.]{0,40}e-?mail|"
                        r"e-?mail\s+addresses?[^.]{0,60}(not|never)\s+(be\s+)?(harvest|collect|used\s+for\s+(unsolicited|commercial))|"
                        r"no\s+(unsolicited|commercial|marketing|sales)\s+(e-?mails?|solicitations?)|"
                        r"(do\s*not|don'?t|not)\s+(consent\s+to\s+(receive|receiving)\s+)?(send\s+)?(us\s+)?unsolicited|"
                        r"no\s+solicit", re.I)
BAD_LOCAL = re.compile(r"^(jobs?|careers?|employment|hiring|resumes?|hr|press|media|privacy|legal|abuse|"
                       r"no-?reply|do-?not-?reply|webmaster|postmaster|admin|support|billing|accounting|"
                       r"invoices?|ap|ar|payables|donations?|sponsorships?|wholesale|distribution|sales)$", re.I)
BAD_DOMAIN = re.compile(r"(example|sentry|wixpress|wix|squarespace|godaddy|domain|yourdomain|email|"
                        r"sentry-next|mysite|website|shopify|untappd|toasttab)\.(com|io|net|org)$", re.I)
GOOD_LOCAL = re.compile(r"^(info|hello|hi|contact|taproom|tap\s*room|cheers|beer|brewery|events?|"
                        r"office|team|owner|general|inquiries|howdy|crew)$", re.I)
CONTACT_TEXT = re.compile(r"contact|about|visit|find\s+us|info", re.I)
FREE_MAIL = {"gmail.com", "yahoo.com", "outlook.com", "hotmail.com", "aol.com", "icloud.com", "me.com", "comcast.net"}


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


def page_emails(soup):
    """Emails a page publishes (mailto: links first, then visible text), and whether the page
    asks not to be emailed."""
    text = " ".join(soup.get_text(" ").split())
    if NO_HARVEST.search(text):
        return [], True
    found = []
    for a in soup.find_all("a", href=True):
        if a["href"].lower().startswith("mailto:"):
            found.append(urllib.parse.unquote(a["href"][7:].split("?")[0]).strip())
    found += EMAIL.findall(text)
    out = []
    for e in found:
        e = e.strip(" .,;:").lower()
        local, _, dom = e.partition("@")
        if (EMAIL.fullmatch(e) and e not in out and not BAD_LOCAL.match(local) and not BAD_DOMAIN.search(dom)
                and not re.search(r"\.(png|jpe?g|gif|webp|svg|css|js)$", dom)):
            out.append(e)
    return out, False


def best_email(candidates, site_url):
    """The brewery's general address: its own domain first, then info@/hello@-style, then
    a free-mail address (plenty of small breweries use Gmail)."""
    host = urllib.parse.urlparse(site_url).netloc.lower().removeprefix("www.")
    root = ".".join(host.split(".")[-2:])

    def rank(e):
        local, _, dom = e.partition("@")
        own = dom == root or dom.endswith("." + root)
        return (0 if own else 1 if dom in FREE_MAIL else 2, 0 if GOOD_LOCAL.match(local) else 1, candidates.index(e))
    ok = [e for e in candidates if rank(e)[0] < 2]     # never an agency's or web designer's address
    return min(ok, key=rank) if ok else None


def soup_of(url):
    from bs4 import BeautifulSoup
    got = get(url)
    if not got:
        return None, None
    html, final = got
    return BeautifulSoup(html.decode("utf-8", "replace"), "html.parser"), final


def email(url, soup=None, final=None):
    """(email, page it was found on) from the home page, else the contact/about page; or
    (None, None). Nothing at all if either page asks not to be emailed."""
    if soup is None:
        soup, final = soup_of(url)
    if soup is None:
        return None, None
    found, refused = page_emails(soup)
    if refused:
        return None, None
    pages = [final]
    if not best_email(found, final):
        home = urllib.parse.urlparse(final).netloc.removeprefix("www.")
        cands = []
        for a in soup.find_all("a", href=True):
            hint = " ".join([a.get_text(" "), a["href"]])
            u = urllib.parse.urljoin(final, a["href"].strip()).split("#")[0]
            p = urllib.parse.urlparse(u)
            if (CONTACT_TEXT.search(hint) and p.scheme in ("http", "https") and not SKIP.search(u)
                    and p.netloc.removeprefix("www.") == home and u.rstrip("/") != final.rstrip("/") and u not in cands):
                cands.append(u)
        cands.sort(key=lambda u: 0 if "contact" in u.lower() else 1)   # the contact page first
        for u in cands[:2]:
            sub, sub_final = soup_of(u)
            if sub is None:
                continue
            more, refused = page_emails(sub)
            if refused:
                return None, None
            found += [e for e in more if e not in found]
            pages.append(sub_final)
            if best_email(found, final):
                break
    best = best_email(found, final)
    if not best:
        return None, None
    return best, pages[0] if best in page_emails(soup)[0] else pages[-1]   # page it was published on


def read_site(url, vid="", avoid=frozenset()):
    """{"menu", "taps", "email", "email_source"} from the brewery's website (all None if unreachable)."""
    soup, final = soup_of(url)
    if soup is None:
        return {"menu": None, "taps": None, "email": None, "email_source": None}
    menu, taps = links(url, vid, avoid, soup, final)
    e, src = email(url, soup, final)
    return {"menu": menu, "taps": taps, "email": e, "email_source": src}


def links(url, vid="", avoid=frozenset(), soup=None, final=None):
    """(menu, taps) from the brewery's home page, or (None, None)."""
    if soup is None:
        soup, final = soup_of(url)
    if soup is None:
        return None, None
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
        r = read_site(url, vid, avoid)
        out[vid] = {**r, "checked": today}
        print(f"{vid:32} menu={r['menu'] or '-'}  taps={r['taps'] or '-'}  email={r['email'] or '-'}")
    json.dump(out, open(out_path, "w"), indent=1, sort_keys=True)
    print(f"{sum(1 for v in out.values() if v['menu'])} with a menu link, "
          f"{sum(1 for v in out.values() if v['taps'])} with a tap list, "
          f"{sum(1 for v in out.values() if v.get('email'))} with an email, of {len(out)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
