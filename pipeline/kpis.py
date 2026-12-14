#!/usr/bin/env python3
"""Weekly Crackem KPI report.

  kpis.py [YYYY-MM-DD] [--history FILE] [--dry-run]

Reports the Monday-to-Sunday week (Eastern time) that starts on the given Monday,
or by default the last finished week, next to the week before it. Emails
aperry@crackem.beer (Aubrey asked for it on 2026-12-14) and appends one row per week to the
history CSV so trends can be charted. --dry-run prints the email instead of sending it.

Counts leave out staff accounts and test breweries (app use: staff accounts only). Needs SUPABASE_URL and
SUPABASE_SERVICE_KEY, plus SENDGRID_API_KEY to send.
"""
import csv
import datetime as dt
import json
import os
import sys
import urllib.request
from zoneinfo import ZoneInfo

TZ = ZoneInfo("America/New_York")
TO = "aperry@crackem.beer"
FROM = {"email": "alerts@whatscrackin.us", "name": "Crackem alerts"}

# (key, label) in report order; None starts a new section with the given title.
ROWS = [
    (None, "People"),
    ("active_users", "Active users (did anything below)"),
    ("new_accounts", "New accounts"),
    ("total_accounts", "Total accounts"),
    (None, "App use"),
    ("app_users", "People who opened the app"),
    ("app_signed_in_users", "  of them signed in"),
    ("app_daily_avg", "Average people per day"),
    ("app_sessions", "App sessions"),
    ("app_sessions_per_user", "Sessions per person"),
    ("app_minutes_median", "Typical session (median minutes)"),
    ("app_minutes_total", "Total minutes in the app"),
    ("app_ios", "iPhone devices"),
    ("app_android", "Android devices"),
    (None, "Check-ins"),
    ("checkins", "Check-ins counted"),
    ("checkin_users", "People who checked in"),
    ("repeat_users", "People with 2+ check-ins"),
    ("first_checkins", "People checking in for the first time"),
    ("checkin_venues", "Breweries visited"),
    ("checkins_auto", "Counted automatically"),
    ("checkins_tap", "Counted after tapping Check in"),
    ("checkins_started", "Check-ins started (incl. not finished)"),
    (None, "Games"),
    ("trivia_rounds", "Trivia rounds played"),
    ("trivia_players", "Trivia players"),
    ("trivia_venues", "Breweries with trivia played"),
    ("trivia_avg_correct", "Trivia average correct (of 10)"),
    ("crackit_plays", "Crack It games"),
    ("crackit_players", "Crack It players"),
    ("crackit_solved", "Crack It solved"),
    ("dc_nights", "Don't Crack nights finished"),
    ("dc_players", "Don't Crack players"),
    ("spins", "Spin Day spins"),
    ("spin_prizes", "Spin Day prizes won"),
    ("spin_prizes_redeemed", "Spin Day prizes redeemed"),
    (None, "Perks and community"),
    ("incentive_redemptions", "Incentives redeemed"),
    ("plus_active", "Active Plus members (end of week)"),
    ("reports", "Listing updates suggested"),
    ("breweries_added", "Breweries added by users"),
]


def rpc(name, body):
    url, key = os.environ.get("SUPABASE_URL"), os.environ.get("SUPABASE_SERVICE_KEY")
    if not url or not key:
        raise SystemExit("SUPABASE_URL and SUPABASE_SERVICE_KEY must be set")
    req = urllib.request.Request(f"{url}/rest/v1/rpc/{name}", method="POST", data=json.dumps(body).encode(),
                                 headers={"apikey": key, "Authorization": f"Bearer {key}",
                                          "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=120) as r:
        return json.loads(r.read() or "null")


def week_bounds(monday):
    start = dt.datetime.combine(monday, dt.time(0), TZ)
    end = dt.datetime.combine(monday + dt.timedelta(days=7), dt.time(0), TZ)
    return start.isoformat(), end.isoformat()


def kpis(monday):
    a, b = week_bounds(monday)
    out = rpc("admin_kpis", {"p_from": a, "p_to": b}) or {}
    out.update(rpc("admin_usage", {"p_from": a, "p_to": b}) or {})
    return out


def change(now, before):
    if now is None or before is None:
        return ""
    d = round(float(now) - float(before), 1)
    d = int(d) if d == int(d) else d
    if d == 0:
        return "same"
    pct = f" ({d / float(before):+.0%})" if before else ""
    return f"{d:+}{pct}"


def fmt(v):
    if v is None:
        return "-"
    return f"{v:,}" if isinstance(v, int) else str(v)


def render(monday, cur, prev):
    sunday = monday + dt.timedelta(days=6)
    title = f"Crackem weekly KPIs: {monday:%b %-d} to {sunday:%b %-d}"
    lines = [title, "Compared with the week before. Staff accounts and test breweries are left out."]
    w = max(len(label) for k, label in ROWS if k) + 2
    for key, label in ROWS:
        if key is None:
            lines += ["", label.upper()]
            continue
        lines.append(f"{label:<{w}}{fmt(cur.get(key)):>8}   {change(cur.get(key), prev.get(key))}")
    by_market = cur.get("checkins_by_market") or {}
    if by_market:
        lines += ["", "CHECK-INS BY AREA"] + [f"{m:<{w}}{n:>8}" for m, n in sorted(by_market.items(), key=lambda x: -x[1])]
    top = cur.get("top_venues") or []
    if top:
        lines += ["", "TOP BREWERIES BY CHECK-INS"] + [f"{t['venue'][:w - 2]:<{w}}{t['checkins']:>8}" for t in top]
    screens = cur.get("top_screens") or []
    if screens:
        lines += ["", "MOST-VIEWED SCREENS (views / people)"] + [
            f"{t['screen'][:w - 2]:<{w}}{t['views']:>8}   {t['people']} people" for t in screens]
    lines += ["", f"Staff activity (not counted above): {cur.get('staff_checkins', 0)} check-ins, "
                  f"{cur.get('staff_trivia_rounds', 0)} trivia rounds.",
              "", "'Active users' means people who checked in, played, or suggested an update. App use counts "
                  "every device that opened the app (signed in or not) and started on Dec 14, 2026; a session "
                  "ends after 30 minutes away."]
    return title, "\n".join(lines)


def save_history(path, monday, cur):
    keys = [k for k, _ in ROWS if k]
    rows = []
    if os.path.exists(path):
        with open(path, newline="") as f:
            rows = [r for r in csv.DictReader(f) if r.get("week_of") != monday.isoformat()]
    rows.append({"week_of": monday.isoformat(), **{k: cur.get(k) for k in keys}})
    rows.sort(key=lambda r: r["week_of"])
    with open(path, "w", newline="") as f:
        wr = csv.DictWriter(f, fieldnames=["week_of", *keys])
        wr.writeheader()
        wr.writerows(rows)


def send(subject, text):
    key = os.environ.get("SENDGRID_API_KEY")
    if not key:
        raise SystemExit("SENDGRID_API_KEY must be set")
    body = {"personalizations": [{"to": [{"email": TO}]}], "from": FROM, "subject": subject,
            "content": [{"type": "text/plain", "value": text}]}
    req = urllib.request.Request("https://api.sendgrid.com/v3/mail/send", method="POST", data=json.dumps(body).encode(),
                                 headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
    urllib.request.urlopen(req, timeout=60).close()


def main(argv):
    args = [a for a in argv if not a.startswith("--")]
    history = None
    if "--history" in argv:
        history = argv[argv.index("--history") + 1]
        args = [a for a in args if a != history]
    if args:
        monday = dt.date.fromisoformat(args[0])
    else:
        today = dt.datetime.now(TZ).date()
        monday = today - dt.timedelta(days=today.weekday() + 7)
    if monday.weekday() != 0:
        raise SystemExit("the week must start on a Monday")
    cur, prev = kpis(monday), kpis(monday - dt.timedelta(days=7))
    subject, text = render(monday, cur, prev)
    if history:
        save_history(history, monday, cur)
    if "--dry-run" in argv:
        print(text)
        return 0
    send(subject, text)
    print("emailed:", subject)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
