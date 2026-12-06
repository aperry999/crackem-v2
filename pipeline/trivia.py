#!/usr/bin/env python3
"""Anytime Trivia staff jobs.

  load <file.csv>      Load question-bank rows (the Sheet's columns: Week of, Category, Question,
                       Correct answer, Wrong answer 1-3, Difficulty, Status, Notes, Fun fact). Notes stay private;
                       Fun fact shows as "Did you know" after the answer. Only Live rows
                       go in; Retired rows come out of the pool. Run Sunday night for Monday's pool.
  themes <file.csv>    Load the Themes tab (Week of, Theme, Description). Week of must be a Monday;
                       a blank Theme clears that week.
  check [N]            Email aperry@crackem.beer if next week or the week after has fewer than N
                       (default 40, enough for two rounds a night) Live questions loaded. Run after the Sunday load.
  report [YYYY-MM-DD]  Write last week's (or the given week's) standings and the non-partner
                       taprooms worth calling to leads-<week>.csv (outreach report).

Needs SUPABASE_URL and SUPABASE_SERVICE_KEY (check also SENDGRID_API_KEY). Add --dry-run to `load` to only check the file.
"""
import csv
import datetime as dt
import json
import os
import re
import sys
import urllib.request

COLS = {"week": "week", "cat": "category", "q": "question", "right": "correct",
        "w1": "wrong answer 1", "w2": "wrong answer 2", "w3": "wrong answer 3",
        "diff": "difficulty", "status": "status", "fact": "fun fact"}


def tidy(s):
    s = (s or "").strip()
    return re.sub(r"\.0+$", "", s) if re.fullmatch(r"-?\d+\.0+", s) else s


def iso(s):
    s = (s or "").strip()
    for fmt in ("%Y-%m-%d", "%m/%d/%Y", "%m/%d/%y", "%b %d, %Y", "%B %d, %Y"):
        try:
            return dt.datetime.strptime(s[:10] if fmt == "%Y-%m-%d" else s, fmt).date().isoformat()
        except ValueError:
            pass
    return None


def parse(path):
    with open(path, newline="", encoding="utf-8-sig") as f:
        rows = list(csv.reader(f))
    head = [h.strip().lower() for h in rows[0]]
    ix = {k: next((i for i, h in enumerate(head) if h.startswith(v)), -1) for k, v in COLS.items()}
    missing = [COLS[k] for k, i in ix.items() if i < 0 and k not in ("diff", "fact")]
    if missing:
        raise SystemExit(f"missing columns: {', '.join(missing)}")
    out, problems, skipped = [], [], 0
    for n, r in enumerate(rows[1:], start=2):
        r += [""] * (len(head) - len(r))
        status = tidy(r[ix["status"]])
        if status not in ("Live", "Retired"):
            skipped += 1
            continue
        row = {"week_of": iso(r[ix["week"]]), "category": tidy(r[ix["cat"]]), "question": tidy(r[ix["q"]]),
               "correct": tidy(r[ix["right"]]), "wrong": [tidy(r[ix[k]]) for k in ("w1", "w2", "w3")],
               "difficulty": tidy(r[ix["diff"]]) if ix["diff"] >= 0 else None, "status": status,
               "fact": tidy(r[ix["fact"]]) if ix["fact"] >= 0 else None}
        answers = [row["correct"], *row["wrong"]]
        bad = ("no week" if not row["week_of"] else "no question" if not row["question"]
               else "missing an answer" if not all(answers)
               else "repeated answer" if len({a.lower() for a in answers}) < 4 else None)
        if bad:
            problems.append(f"row {n}: {bad}")
        else:
            out.append(row)
    return out, problems, skipped


def rpc(name, body):
    url, key = os.environ.get("SUPABASE_URL"), os.environ.get("SUPABASE_SERVICE_KEY")
    if not url or not key:
        raise SystemExit("SUPABASE_URL and SUPABASE_SERVICE_KEY must be set")
    req = urllib.request.Request(f"{url}/rest/v1/rpc/{name}", method="POST", data=json.dumps(body).encode(),
                                 headers={"apikey": key, "Authorization": f"Bearer {key}",
                                          "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read() or "null")


def load(path, dry):
    rows, problems, skipped = parse(path)
    for p in problems:
        print("skip", p, file=sys.stderr)
    print(f"{len(rows)} rows to load, {skipped} not Live, {len(problems)} with problems")
    if dry or not rows:
        return 0 if rows or not problems else 1
    res = rpc("trivia_load_questions", {"p_rows": rows})
    print(json.dumps(res))
    short = {w: n for w, n in (res.get("weeks") or {}).items() if n < 10}
    if short:
        print(f"WARNING: under 10 Live questions for {short}; trivia won't open that week", file=sys.stderr)
        return 2
    return 0


def load_themes(path):
    with open(path, newline="", encoding="utf-8-sig") as f:
        rows = list(csv.reader(f))
    if not rows:
        print("empty file")
        return 1
    head = [h.strip().lower() for h in rows[0]]
    ix = lambda name: next((i for i, h in enumerate(head) if h.startswith(name)), -1)
    wk, th, ds = ix("week"), ix("theme"), ix("description")
    if wk < 0 or th < 0:
        raise SystemExit("missing columns: need Week of and Theme")
    out, problems = [], []
    for n, r in enumerate(rows[1:], start=2):
        r += [""] * (len(head) - len(r))
        if not any(c.strip() for c in r):
            continue
        week = iso(r[wk])
        if not week:
            problems.append(f"row {n}: no week")
        elif dt.date.fromisoformat(week).weekday() != 0:
            problems.append(f"row {n}: {week} isn't a Monday")
        else:
            out.append({"week_of": week, "theme": tidy(r[th]), "description": tidy(r[ds]) if ds >= 0 else ""})
    for p in problems:
        print("skip", p, file=sys.stderr)
    print(f"{len(out)} theme rows, {len(problems)} with problems")
    if out:
        print(json.dumps(rpc("trivia_load_themes", {"p_rows": out})))
    return 2 if problems else 0


ALERT_TO = "aperry@crackem.beer"
ALERT_FROM = {"email": "alerts@whatscrackin.us", "name": "Crackem alerts"}
SHEET = "https://docs.google.com/spreadsheets/d/1cCeUO04onWOpSpEOCvyyF1UA2cuQtdrmRpgJmkRhrXs/edit"


def upcoming_weeks(today=None):
    """The next two pools: the Monday after today, and the Monday after that."""
    today = today or dt.date.today()
    nxt = today + dt.timedelta(days=7 - today.weekday())
    return [nxt.isoformat(), (nxt + dt.timedelta(days=7)).isoformat()]


def live_counts(weeks):
    url, key = os.environ.get("SUPABASE_URL"), os.environ.get("SUPABASE_SERVICE_KEY")
    if not url or not key:
        raise SystemExit("SUPABASE_URL and SUPABASE_SERVICE_KEY must be set")
    q = f"{url}/rest/v1/trivia_questions?select=week_of&retired=is.false&week_of=in.({','.join(weeks)})"
    req = urllib.request.Request(q, headers={"apikey": key, "Authorization": f"Bearer {key}"})
    with urllib.request.urlopen(req, timeout=60) as r:
        rows = json.loads(r.read())
    return {w: sum(1 for x in rows if x["week_of"] == w) for w in weeks}


def low_mail(counts, need):
    short = {w: n for w, n in counts.items() if n < need}
    if not short:
        return None
    fmt = lambda w: dt.date.fromisoformat(w).strftime("%b %-d")
    lines = [f"- Week of {fmt(w)}: {n} Live question{'s' if n != 1 else ''} loaded" for w, n in short.items()]
    first = min(short)
    note = ("Trivia won't open that week until it has at least 10." if short[first] < 10
            else "Trivia still plays (it needs 10), but rounds will repeat questions more often.")
    return {
        "subject": f"Trivia: {len(short)} upcoming week{'s' if len(short) > 1 else ''} under {need} questions",
        "text": f"These upcoming trivia weeks have fewer than {need} Live questions:\n\n" + "\n".join(lines)
                + f"\n\n{note}\n\nAdd rows and set Status to Live in the question bank:\n{SHEET}\n\n"
                + "They load every Sunday at 9:13 PM ET, or paste them under You > Trivia questions in the app.",
    }


def check(need):
    counts = live_counts(upcoming_weeks())
    print(json.dumps(counts))
    m = low_mail(counts, need)
    if not m:
        return 0
    key = os.environ.get("SENDGRID_API_KEY")
    if not key:
        raise SystemExit("SENDGRID_API_KEY must be set")
    body = {"personalizations": [{"to": [{"email": ALERT_TO}]}], "from": ALERT_FROM, "subject": m["subject"],
            "content": [{"type": "text/plain", "value": m["text"]}]}
    req = urllib.request.Request("https://api.sendgrid.com/v3/mail/send", method="POST", data=json.dumps(body).encode(),
                                 headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
    urllib.request.urlopen(req, timeout=60).close()
    print("emailed:", m["subject"])
    return 0


def report(week, out_dir):
    if not week:  # last finished week: the Monday before this week's Monday
        today = dt.date.today()
        week = (today - dt.timedelta(days=today.weekday() + 7)).isoformat()
    data = rpc("trivia_week_report", {"p_week": week}) or []
    os.makedirs(out_dir, exist_ok=True)
    path = os.path.join(out_dir, f"leads-{week}.csv")
    fields = ["city_key", "city_rank", "venue", "venue_id", "tier", "players", "score", "top_player", "top_score", "admin_email", "call"]
    with open(path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields, extrasaction="ignore")
        w.writeheader()
        for r in data:
            r["call"] = "yes" if r.get("tier") != "verified" else ""
            w.writerow(r)
    print(f"{len(data)} taprooms -> {path}")
    return 0


if __name__ == "__main__":
    a = [x for x in sys.argv[1:] if not x.startswith("--")]
    if not a or a[0] not in ("load", "themes", "check", "report"):
        print(__doc__)
        sys.exit(1)
    if a[0] == "load":
        sys.exit(load(a[1], "--dry-run" in sys.argv))
    if a[0] == "themes":
        sys.exit(load_themes(a[1]))
    if a[0] == "check":
        sys.exit(check(int(a[1]) if len(a) > 1 else 40))
    sys.exit(report(a[1] if len(a) > 1 else None, os.environ.get("TRIVIA_OUT", "/mnt/project-files/trivia")))
