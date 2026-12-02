"""Daily digest of what Crackem users sent in: Suggest an update, and Add a brewery.

Low-risk fixes already applied themselves (see migration 20261205000000_community_updates.sql);
this lists everything since the last digest, with what needs a person at the top:
  * breweries hidden as closed (2 people said so): undo by setting status back to 'active'
  * wrong hours (with what the person typed), wrong pins, anything else
  * breweries people added (live already; inside Orlando/Charlotte, add them to the registry)
  * dogs/kids answers and hours confirmations, for the record

  python3 community_digest.py            prints the digest (subject line first), marks nothing
  python3 community_digest.py --mark     prints it and marks those items as sent
Prints nothing when there is nothing new. Never prints who sent what.

Usage: SUPABASE_URL=... SUPABASE_SERVICE_KEY=sb_secret_... python3 community_digest.py [--mark]
"""
import datetime as dt
import json
import os
import sys
import urllib.parse
import urllib.request

APP = "https://supabase.com/dashboard/project/dxdeqsoixtrbxyyhefdg/editor"   # venues table to fix by hand
NIGHTLY = {"orlando", "charlotte"}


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


LABEL = {
    "closed": "Closed for good", "hours_wrong": "Hours are wrong", "location_wrong": "Address or pin is wrong",
    "other": "Something else", "dogs": "Dogs", "kids": "Kids", "hours_right": "Hours confirmed",
}
VALUE = {"welcome": "welcome", "patio_only": "patio only", "not_allowed": "not allowed", "adults_only": "21+ only"}


def where(v):
    return ", ".join(x for x in (v.get("town"), v.get("market_id")) if x)


def build():
    reports = call("GET", "/venue_reports?select=id,venue_id,kind,value,note,outcome,created_at,"
                   "venues(name,town,market_id,status)&digested_at=is.null&order=created_at.asc") or []
    added = call("GET", "/venues?select=id,name,town,address,market_id,website,status,created_at"
                 "&added_by=not.is.null&added_digested_at=is.null&order=created_at.asc") or []
    if not reports and not added:
        return None, [], []
    act, fyi = [], []
    hidden = {r["venue_id"] for r in reports if r["outcome"] == "hidden"}
    for vid in sorted(hidden):
        v = next(r["venues"] for r in reports if r["venue_id"] == vid)
        act.append(f"- HIDDEN as closed: {v['name']} ({where(v)}), 2+ people said it closed. "
                   f"If it's open, set status back to 'active' (id {vid}).")
    for r in reports:
        v = r["venues"] or {}
        name = f"{v.get('name')} ({where(v)}, id {r['venue_id']})"
        val = VALUE.get(r["value"] or "", (r["value"] or "").replace("until ", "until "))
        line = f"{LABEL[r['kind']]}: {name}" + (f": {val}" if val else "") + (f'\n    "{r["note"]}"' if r["note"] else "")
        if r["kind"] in ("hours_wrong", "location_wrong", "other"):
            act.append("- " + line)
        elif r["kind"] == "closed" and r["venue_id"] not in hidden:
            fyi.append("- " + line + " (1 person so far; hidden after a second)")
        elif r["kind"] in ("dogs", "kids"):
            fyi.append("- " + line + (" (now shown: 2+ agree)" if r["outcome"] == "applied" else " (needs one more to agree)"))
        elif r["kind"] == "hours_right":
            fyi.append("- " + line)
    new = []
    for v in added:
        reg = " Add it to the registry sheet." if v["market_id"] in NIGHTLY else ""
        new.append(f"- {v['name']}: {v.get('address') or 'pinned where they stood'} ({where(v)}, id {v['id']}).{reg}")
    parts = []
    if act:
        parts += ["NEEDS YOU", *act, ""]
    if new:
        parts += ["BREWERIES PEOPLE ADDED (live now; hours, website and logo are filled in overnight)", *new, ""]
    if fyi:
        parts += ["FOR THE RECORD", *fyi, ""]
    parts.append(f"Fix anything by hand in the venues table: {APP}")
    n = len(act)
    subject = (f"Crackem community: {n} to check" if n else "Crackem community: nothing to check") \
        + (f", {len(added)} brewer{'y' if len(added) == 1 else 'ies'} added" if added else "")
    return subject + "\n\n" + "\n".join(parts), [r["id"] for r in reports], [v["id"] for v in added]


def main(argv):
    if not os.environ.get("SUPABASE_URL") or not os.environ.get("SUPABASE_SERVICE_KEY"):
        print("SUPABASE_URL and SUPABASE_SERVICE_KEY must be set", file=sys.stderr)
        return 2
    text, report_ids, venue_ids = build()
    if not text:
        return 0
    print(text)
    if "--mark" in argv:
        now = dt.datetime.now(dt.timezone.utc).isoformat()
        for i in range(0, len(report_ids), 100):
            call("PATCH", f"/venue_reports?id=in.({','.join(map(str, report_ids[i:i + 100]))})", {"digested_at": now})
        for i in range(0, len(venue_ids), 100):
            ids = ",".join(urllib.parse.quote(x) for x in venue_ids[i:i + 100])
            call("PATCH", f"/venues?id=in.({ids})", {"added_digested_at": now})
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
