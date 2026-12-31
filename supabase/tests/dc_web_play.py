#!/usr/bin/env python3
"""Liebation in the browser: guests (anonymous users) joining from the web page.

Runs against the same scratch database as dont_crack_sim.py (never the live project). auth.jwt()
must be stubbed to return is_anonymous from auth.users for the test.uid user, as well as auth.uid().

    python3 supabase/tests/dc_web_play.py "dbname=dc user=postgres"
"""
import json
import random
import sys
import uuid
from datetime import datetime, timedelta

import psycopg2

DSN = sys.argv[1] if len(sys.argv) > 1 else "dbname=dc user=postgres"
FAILS, TAG = [], uuid.uuid4().hex[:6]
c = psycopg2.connect(DSN)
c.autocommit = True
now = None


def q(sql, args=(), uid=None, role=None):
    """role: run as the API would, so grants are tested too."""
    cur = c.cursor()
    cur.execute("select set_config('test.uid', %s, false), set_config('dc.now', %s, false)", (str(uid or ""), now.isoformat() if now else ""))
    try:
        if role:
            cur.execute(f"set role {role}")
        cur.execute(sql, args)
        return cur.fetchall() if cur.description else []
    finally:
        c.cursor().execute("reset role")


def v(sql, args=(), uid=None, role=None):
    r = q(sql, args, uid, role)
    return r[0][0] if r else None


def refused(sql, args, uid=None, role=None):
    try:
        q(sql, args, uid, role)
        return False
    except psycopg2.Error:
        return True


def check(name, ok, detail=""):
    print(("PASS  " if ok else "FAIL  ") + name + (f"  ({detail})" if not ok else ""))
    if not ok:
        FAILS.append(name)


def user(anon=False):
    u = str(uuid.uuid4())
    q("insert into auth.users (id, email, is_anonymous) values (%s, %s, %s)", (u, None if anon else f"{u[:8]}@web.sim", anon))
    return u


def setting(k, val):
    q("insert into app_config (key, value) values (%s, %s) on conflict (key) do update set value = excluded.value", (k, str(val)))


LAT, LON = 28.45, -81.30
M_LAT = 1 / 111320  # degrees of latitude per metre
q("insert into markets (id, name, center, tz) values ('webt', 'webt', st_setsrid(st_makepoint(%s,%s),4326)::geography, 'America/New_York') on conflict do nothing", (LON, LAT))
admin = user()
q("insert into admins (user_id) values (%s)", (admin,))
for i in range(60):
    q("insert into dc_questions (kind, question, answer, house_lies, status, family_safe) values ('general', %s, %s, %s, 'approved', true)",
      (f"[{TAG}] web q {i}?", f"truth {TAG} {i} zq", [f"hl a {TAG} {i}", f"hl b {TAG} {i}", f"hl c {TAG} {i}"]))


def venue(owner=None):
    vid = f"web-{uuid.uuid4().hex[:8]}"
    q("insert into venues (id, market_id, name, status, location, test_owner) values (%s,'webt',%s,'active', st_setsrid(st_makepoint(%s,%s),4326)::geography, %s)",
      (vid, "Web Brewing " + vid[-4:], LON, LAT, owner))
    return vid


def lobby(vid):
    global now
    now = now or v("select date_trunc('minute', now())") + timedelta(minutes=1)
    start = now + timedelta(minutes=10)
    local = v("select (%s::timestamptz at time zone venue_tz(%s))::timestamp", (start, vid))
    nid = v("select dc_schedule_night(array[%s], %s, 'family', null, false)", (vid, local), uid=admin)["ids"][0]
    v("select dc_touch(%s)", (nid,))
    return nid


def get(nid, col):
    return v(f"select {col} from dc_nights where id = %s", (nid,))


def web_join(nid, u, name="Sam Reed", metres=20, acc=30, code=None, adult=True):
    return v("select dc_web_join(%s,%s,%s,%s,%s,%s,%s)", (nid, code, name, adult, LAT + metres * M_LAT, LON, acc), uid=u, role="authenticated")


def web_check(nid, metres, acc, code=None):
    return v("select dc_web_check(%s,%s,%s,%s,%s)", (nid, code, LAT + metres * M_LAT, LON, acc), role="anon")["result"]


print("== Who gets in")
vid = venue()
setting(f"dc_web_play:venue:{vid}", 1)
nid = lobby(vid)
info = v("select dc_web_night(null, %s)", (vid,), role="anon")
check("the venue link finds tonight's night without signing in", info["night_id"] == nid and info["web"] is True, str(info))
check("the link doesn't give away the room code", get(nid, "room_code") not in json.dumps(info))
check("at the bar: here", web_check(nid, 20, 30) == "here")
check("a friend at home, 5 km away: far", web_check(nid, 5000, 30) == "far")
check("next door, 400 m away: far", web_check(nid, 400, 30) == "far")
check("just outside the fence but the reading is rough: can't tell", web_check(nid, 220, 100) == "vague")
check("precise location off (accurate to 3 km): can't tell", web_check(nid, 20, 3000) == "vague")
check("precise location off, 50 km away: far", web_check(nid, 50000, 3000) == "far")
check("no location: can't tell", v("select dc_web_check(%s,null,null,null,null)", (nid,), role="anon")["result"] == "vague")
g = [user(True) for _ in range(6)]
r = web_join(nid, g[0], metres=5000)
check("a friend at home can't join", r == {"ok": False, "reason": "too_far"}, str(r))
check("...and nothing about them is kept", v("select count(*) from dc_players where user_id=%s", (g[0],)) == 0 and v("select count(*) from dc_web_passes where user_id=%s", (g[0],)) == 0)
check("a rough reading can't join", web_join(nid, g[0], acc=3000)["reason"] == "vague")
check("a missing accuracy can't join", web_join(nid, g[0], acc=None)["reason"] == "vague")
check("skipping the page and calling the app's join is refused", refused("select dc_join(%s,%s,%s,null)", (nid, LAT, LON), g[0], "authenticated"))
check("under-21 box not ticked is refused", web_join(nid, g[0], adult=False)["reason"] == "adult")
check("signed out is refused", refused("select dc_web_join(%s,null,'Sam',true,%s,%s,20)", (nid, LAT, LON), None, "anon"))

print("== Names")
for nm, want in (("S", "name_short"), ("x" * 21, "name_long"), ("<b>Sam", "name_chars"), ("Dick", "name_blocked"), ("fuckface", "name_blocked")):
    check(f"name {nm[:8]!r} is refused", web_join(nid, g[0], name=nm).get("reason") == want, str(web_join(nid, g[0], name=nm)))
check("at the bar, Sam Reed joins", web_join(nid, g[0])["ok"])
check("shown as Sam R.", v("select dc_state(%s)", (nid,), uid=g[0])["me"]["name"] == "Sam R.")
check("a second Sam R is asked for a different name", web_join(nid, g[1], name="sam ross")["reason"] == "name_taken")
check("Al (2 letters), José and O'Neil are fine", all(web_join(nid, u, name=n)["ok"] for u, n in ((g[1], "Al"), (g[2], "José"), (g[3], "O'Neil B"))))
check("joining twice is harmless", web_join(nid, g[0]).get("already") is True)
check("recorded as browser players", v("select array_agg(distinct join_method) from dc_players where night_id=%s", (nid,)) == ["web"])

print("== Guests only play Liebation")
check("no check-in, no check-in email, no refusal logged", v("select count(*) from checkins where user_id=any(%s::uuid[])", (g,)) == 0 and v("select count(*) from checkin_refusals where user_id=any(%s::uuid[])", (g,)) == 0)
check("a guest can't check in", refused("select check_in(%s,%s,%s)", (vid, LAT, LON), g[0], "authenticated"))
check("a guest can't start trivia", refused("insert into trivia_rounds (user_id, venue_id) values (%s,%s)", (g[0], vid), g[0]))
check("a guest can't report a brewery closed", refused("select suggest_update(%s,'closed','x',null)", (vid,), g[0], "authenticated"))
check("a guest can't add a brewery", refused("insert into venues (id, market_id, name) values ('x-guest','webt','x')", (), g[0]))
app = user()
q("insert into profiles (id, trivia_name) values (%s,'App Player') on conflict (id) do update set trivia_name='App Player'", (app,))
check("an app player still joins the usual way", v("select dc_join(%s,%s,%s,null)", (nid, LAT, LON), uid=app, role="authenticated")["ok"])
check("...and is still checked in", v("select count(*) from checkins where user_id=%s", (app,)) == 1)
check("...and recorded as before", v("select join_method from dc_players where user_id=%s", (app,)) == "geofence")

print("== A whole night, every call from a guest's phone")
players = g[:4] + [app]


def step(nid, caller, skip=()):
    """Everyone acts, the clock runs out, and a guest's phone moves the night on."""
    global now
    if get(nid, "status") == "live" and get(nid, "phase") == "write":
        nq = get(nid, "current_nq_id")
        for (u,) in q("select u::text from dc_active(%s) u", (nq,)):
            r = v("select dc_submit_fake(%s,%s)", (nq, f"fake {u[:6]} {random.randint(0, 10**9)}"), uid=u, role="authenticated")
            assert r["ok"], r
    elif get(nid, "status") == "live" and get(nid, "phase") == "vote":
        nq = get(nid, "current_nq_id")
        for u, o in q("select user_id::text, options[1]::text from dc_vote_sets where nq_id=%s", (nq,)):
            r = v("select dc_vote(%s,%s)", (nq, o), uid=u, role="authenticated")
            assert r["ok"], r
    now = max(now, get(nid, "phase_ends_at"))
    v("select dc_advance(%s)", (nid,), uid=caller, role="authenticated")


r = v("select dc_web_still_here(%s,%s,%s,20)", (nid, LAT, LON), uid=g[0], role="authenticated")
check("still-here too early is not counted", r["reason"] == "not_yet", str(r))
done_here = False
for _ in range(400):
    if get(nid, "status") == "finished":
        break
    step(nid, g[0])
    if not done_here and get(nid, "round_no") == 3:
        done_here = True
        here = lambda u, m: v("select dc_web_still_here(%s,%s,%s,20)", (nid, LAT + m * M_LAT, LON), uid=u, role="authenticated")
        check("after 15 minutes at the bar it counts", all(here(u, 10)["ok"] for u in g[:2]))
        check("someone who went home doesn't count", here(g[2], 5000)["reason"] == "too_far")
        # g[3] never confirms.
        now_ = now
        q("update checkins set status='confirmed', confirmed_at=%s, dwell_from=%s where user_id=%s", (now_, now_, app))
check("the night finished with a guest's phone running it", get(nid, "status") == "finished", get(nid, "status"))
el = dict(q("select user_id::text, eligible from dc_players where night_id=%s", (nid,)))
check("guests confirmed at the bar can place", el[g[0]] and el[g[1]], str(el))
check("guests who left or never confirmed can't", not el[g[2]] and not el[g[3]], str(el))
check("the app player's check-in still counts", el[app] is True)
check("the brewery is billed for browser players too", v("select player_count from dc_bills where night_id=%s", (nid,)) == 5)
check("a guest's phone gave out the top-3 badges without an error", v("select count(*) from dc_players where night_id=%s and place<=3", (nid,)) == 3)
check("no coordinates stored for guests", v("select count(*) from information_schema.columns where table_name in ('dc_web_here','dc_web_passes') and (column_name ~ 'lat|lon|loc|acc')") == 0
      and v("select count(*) from geo_events where user_id=any(%s::uuid[])", (g,)) == 0 and v("select count(*) from arrivals where user_id=any(%s::uuid[])", (g,)) == 0)

print("== Rematch")
if get(nid, "rematch_state") == "voting":
    ok = [v("select dc_rematch_vote(%s,true,null)", (nid,), uid=u, role="authenticated") for u in players]
    now = max(now, get(nid, "phase_ends_at"))
    v("select dc_advance(%s)", (nid,), uid=g[0], role="authenticated")
    rid = get(nid, "rematch_night_id")
    check("yes voters move into the rematch, guests included", rid and v("select count(*) from dc_players where night_id=%s", (rid,)) == 5, str(ok))
    if rid:
        for _ in range(400):
            if get(rid, "status") == "finished":
                break
            step(rid, g[1])
        el = dict(q("select user_id::text, eligible from dc_players where night_id=%s", (rid,)))
        check("being confirmed earlier tonight carries into the rematch", el[g[0]] and not el[g[3]], str(el))
else:
    check("rematch vote opened", False, str(get(nid, "rematch_state")))

print("== Switches and test breweries")
v2 = venue()
n2 = lobby(v2)
check("off by default", v("select dc_web_night(null,%s)", (v2,), role="anon")["web"] is False)
u2 = user(True)
check("...and joining is refused", web_join(n2, u2)["reason"] == "web_off")
owner = user()
q("insert into admins (user_id) values (%s)", (owner,))
tv = venue(owner)
n3 = lobby(tv)
code = get(n3, "room_code")
check("a test brewery isn't found by its id", v("select dc_web_night(null,%s)", (tv,), role="anon") is None)
check("...but is by its room code", v("select dc_web_night(%s,null)", (code.lower(),), role="anon")["night_id"] == n3)
check("a guest without the code can't see or join it", web_join(n3, u2)["reason"] == "not_found" and v("select dc_state(%s)", (n3,), uid=u2) is None)
check("a guest with the code can", web_join(n3, u2, code=code)["ok"] and v("select dc_state(%s)", (n3,), uid=u2, role="authenticated")["joined"])

print("== Reports")
k = v("select admin_kpis(now() - interval '1 day', now() + interval '1 day')")
real = v("select count(*) from profiles p join auth.users u on u.id=p.id where not coalesce(u.is_anonymous,false) and p.id not in (select user_id from admins)")
check("browser players aren't counted as new accounts", k["new_accounts"] == real, f"{k['new_accounts']} vs {real}")

print(f"\n{len(FAILS)} failed" if FAILS else "\nAll passed")
sys.exit(len(FAILS))
