"""First-check-in note to a brewery (US only). Drafts only: Aubrey reviews and sends each one.

A brewery's first confirmed Crackem check-in queues it in venue_outreach (database trigger, US
markets only). Each night:

  python3 brewery_outreach.py pending
      prints a JSON list of drafts to create in Gmail (aperry@crackem.beer):
      [{"venue_id", "to", "subject", "body"}]. Venues with no admin email wait up to 7 days
      (an Overture brewery's page, and so its email, is built the night after the check-in),
      then are marked skipped. An address that opted out, or was already emailed for another
      location, is skipped too.
  python3 brewery_outreach.py drafted <venue_id> <gmail_draft_id>
      records that the draft was made, so it is never drafted again.
  python3 brewery_outreach.py optout <email> [venue_id]
      a reply asking to stop (STOP, unsubscribe, remove me): that address is never drafted to
      again. CAN-SPAM wants opt-outs honoured within 10 business days; nightly is well inside.

The note follows CAN-SPAM: honest sender (Aubrey at Crackem) and subject, Crackem's postal
address, and a plain "reply STOP" opt-out. Sent by hand from Gmail, never through SendGrid
(its terms forbid emailing addresses gathered from websites, and it carries the sign-in codes).

Usage: SUPABASE_URL=... SUPABASE_SERVICE_KEY=sb_secret_... python3 brewery_outreach.py pending
"""
import datetime as dt
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

ADDRESS = "1001 N Orange Avenue, Orlando, FL 32801"
WAIT_DAYS = 7


def call(method, path, body=None):
    key = os.environ["SUPABASE_SERVICE_KEY"]
    h = {"apikey": key, "Content-Type": "application/json", "Prefer": "return=minimal"}
    if not key.startswith("sb_"):
        h["Authorization"] = "Bearer " + key
    req = urllib.request.Request(os.environ["SUPABASE_URL"].rstrip("/") + "/rest/v1" + path, method=method,
                                 headers=h, data=json.dumps(body).encode() if body is not None else None)
    with urllib.request.urlopen(req, timeout=60) as r:
        txt = r.read().decode()
        return json.loads(txt) if txt else None


def note(name, town):
    where = f"{name} in {town}" if town else name
    subject = f"First Crackem check-in at {name}"
    body = f"""Hi {name} team,

I'm Aubrey, founder of Crackem, an app that helps people find local breweries and what's on at them. One of our members just checked in at {where}, the first Crackem check-in there.

Your brewery already has a page in the app, built from your website. If you'd like to check your hours are right, or post your own events and specials there, just reply to this email and I'll set you up.

Cheers,
Aubrey
Crackem
crackem.beer
{ADDRESS}

You're getting this one-time note because this address is listed on your website. Reply STOP and we won't email you again."""
    return subject, body


def pending():
    rows = call("GET", "/venue_outreach?select=venue_id,first_checkin_at,"
                "venues(name,town,admin_email)&drafted_at=is.null&skipped=is.null&opted_out_at=is.null"
                "&order=first_checkin_at.asc") or []
    if not rows:
        return []
    optouts = {r["email"].lower() for r in call("GET", "/email_optouts?select=email") or []}
    emailed = {(r["email"] or "").lower() for r in call("GET", "/venue_outreach?select=email&drafted_at=not.is.null") or []}
    cutoff = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=WAIT_DAYS)
    out = []
    for r in rows:
        v, vid = r["venues"] or {}, r["venue_id"]
        to = (v.get("admin_email") or "").lower()
        skip = None
        if not to:
            if dt.datetime.fromisoformat(r["first_checkin_at"]) < cutoff:
                skip = "no_email"
            else:
                continue          # its page (and email) may be built tonight
        elif to in optouts:
            skip = "opted_out"
        elif to in emailed:
            skip = "already_emailed"   # same address as another location: one note is enough
        if skip:
            call("PATCH", f"/venue_outreach?venue_id=eq.{urllib.parse.quote(vid)}", {"skipped": skip, "email": to or None})
            continue
        emailed.add(to)
        subject, body = note(v["name"], v.get("town"))
        out.append({"venue_id": vid, "to": to, "subject": subject, "body": body})
    return out


def main(argv):
    if not os.environ.get("SUPABASE_URL") or not os.environ.get("SUPABASE_SERVICE_KEY"):
        print("SUPABASE_URL and SUPABASE_SERVICE_KEY must be set", file=sys.stderr)
        return 2
    cmd = argv[1] if len(argv) > 1 else ""
    now = dt.datetime.now(dt.timezone.utc).isoformat()
    if cmd == "pending":
        print(json.dumps(pending(), indent=1))
    elif cmd == "drafted" and len(argv) == 4:
        vid = urllib.parse.quote(argv[2])
        v = call("GET", f"/venues?select=admin_email&id=eq.{vid}") or [{}]
        call("PATCH", f"/venue_outreach?venue_id=eq.{vid}",
             {"drafted_at": now, "draft_id": argv[3], "email": (v[0].get("admin_email") or "").lower() or None})
    elif cmd == "optout" and len(argv) in (3, 4):
        email = argv[2].strip().lower()
        try:
            call("POST", "/email_optouts", {"email": email, "venue_id": argv[3] if len(argv) == 4 else None})
        except urllib.error.HTTPError as e:
            if e.code != 409:          # already opted out
                raise
        call("PATCH", f"/venue_outreach?email=eq.{urllib.parse.quote(email)}", {"opted_out_at": now})
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
