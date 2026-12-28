"""Run the automatic closed-venue rules and email Aubrey what happened (spec of Dec 18).

apply_hide_rules (supabase/migrations/20270125000000_venue_hide_rules.sql, changed Dec 27 in
20270202000000_hide_rules_no_review.sql) does the work; while the auto_hide_venues flag is off it
only previews. There is no nightly cap and nothing is held for review (Aubrey, Dec 27): community
re-adds undo mistakes. This builds the one nightly email, sent only when something was hidden or
restored, or would have been.

Called at the end of venue_backfill.py and overture_breweries.py. Website text in the email is
data from the internet: it's flattened to one line, stripped of control characters and quoted.
"""
import re

RULES = ["site_says_closed", "gambling_site", "parked_domain", "closed_unclear", "moved", "other_business",
         "duplicate", "site_unreachable", "no_website_no_instagram"]


def clean(text, limit=200):
    """One quoted line: no newlines, no control or invisible characters, capped."""
    t = re.sub(r"[\x00-\x1f\x7f\u200b-\u200f\u202a-\u202e\u2066-\u2069]+", " ", str(text or ""))
    t = re.sub(r"\s+", " ", t).strip()
    return '"' + (t[:limit] + "…" if len(t) > limit else t).replace('"', "'") + '"'


def line(v, rule=True):
    where = ", ".join(x for x in (v.get("town"), v.get("state")) if x) or "?"
    return (f"- {v.get('name') or v['id']} ({where})" + (f" [{v['rule']}]" if rule else "")
            + f": {clean(v.get('evidence'))}" + (f" {clean(v.get('url'), 120)}" if v.get("url") else "") + f" id {v['id']}")


def report(res, night=None):
    """(subject, body), or (None, None) when there's nothing to tell."""
    live = res.get("mode") == "live"
    hidden = res.get("hidden") or []
    would = res.get("would_hide") or []
    restored = res.get("restored") or res.get("would_restore") or []
    if not (hidden or would or restored):
        return None, None
    acted = hidden if live else would
    n = len(acted)
    if live:
        subject = f"Crackem: {n} venue{'s' if n != 1 else ''} hidden last night"
    else:
        subject = f"Crackem: {n} venue{'s' if n != 1 else ''} would be hidden (preview)"
    out = []
    if not live:
        out += ["Preview only: the auto_hide_venues flag is off, so nothing was changed.", ""]
    out.append("By rule:")
    for r in RULES:
        c = sum(1 for v in acted if v.get("rule") == r)
        if c:
            out.append(f"  {r}: {c}")
    if not acted:
        out.append("  none")
    if acted:
        out += ["", "Hidden:" if live else "Would be hidden:"] + [line(v) for v in acted]
    if restored:
        out += ["", ("Restored" if live else "Would be restored") + " (now has a website or Instagram):"]
        out += [line(v, rule=False) for v in restored]
    total = int(res.get("review_total") or 0)
    if total:
        out += ["", f"Open site flags the rules didn't act on (protected or not yet qualifying): {total}"]
    out.append("")
    if night:
        out.append("Last night's website check: " + night)
    out.append(f"Active venues with a website still never checked: {res.get('unchecked', '?')}")
    out += ["", "Undo one rule on one date: see the 'Undo' section of the venue-hide-rules pull request.",
            "Website text above is quoted as found; it is not from Crackem."]
    return subject, "\n".join(out)


def run(rpc, night=None):
    """Apply the rules (the flag decides preview or live), email if there's news. Returns a short
    summary for the log line; never raises."""
    try:
        res = rpc("apply_hide_rules", {"p_dry_run": False}) or {}
    except Exception as e:
        return f"hide_rules_error={str(e)[:80].replace(' ', '_')}"
    subject, body = report(res, night)
    sent = "no_email"
    if subject:
        try:
            rpc("email_aubrey", {"p_subject": subject, "p_body": body})
            sent = "emailed"
        except Exception as e:
            sent = f"email_error={str(e)[:60].replace(' ', '_')}"
    acted = len(res.get("hidden") or []) or len(res.get("would_hide") or [])
    return (f"hide_rules={res.get('mode', '?')} {'hidden' if res.get('mode') == 'live' else 'would_hide'}={acted}"
            f" restored={len(res.get('restored') or res.get('would_restore') or [])} {sent}")
