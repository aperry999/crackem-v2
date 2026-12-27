#!/usr/bin/env python3
"""Per-night break length (Aubrey, Dec 22), against a scratch database with every migration applied.

    python3 supabase/tests/dc_break_test.py "dbname=dc host=/var/run/postgresql"

Reuses the helpers at the top of dont_crack_sim.py (fake users, test clock). Never run it against
the live project.
"""
import os
import sys
from datetime import timedelta

SIM = os.path.join(os.path.dirname(os.path.abspath(__file__)), "dont_crack_sim.py")
src = open(SIM).read()
exec(compile(src[:src.index("\ndef expected_len")], SIM, "exec"))  # noqa: S102 - our own test helpers


def sched(vid, mins, start):
    tz = db.v("select venue_tz(%s)", (vid,))
    local = db.v("select (%s::timestamptz at time zone %s)::timestamp", (start, tz))
    return db.v("select dc_schedule_night(array[%s], %s, 'family', null, true, true, null, %s)", (vid, local, mins), uid=ADMIN)


def to_break(nid, users):
    """Play round 1 until the night is in its break."""
    while night(nid)["phase"] != "break":
        n = night(nid)
        if n["phase"] == "write":
            nq = n["current_nq_id"]
            for u in [r[0] for r in db.q("select u::text from dc_active(%s) u", (nq,))]:
                db.v("select dc_submit_fake(%s,%s)", (nq, f"fake {u[:6]} {n['q_no']}"), uid=u)
        db.now = max(db.now, to_dt(night(nid)["phase_ends_at"]))
        advance(nid)
        assert night(nid)["status"] == "live", night(nid)["status"]


vid, lat, lon = make_venue("dcsim_orl")
users = make_users(4, "brk")
for u in users:
    confirm_checkin(u, vid)

bad = None
try:
    sched(vid, 0.1, db.now + timedelta(minutes=30))
except Exception as e:  # noqa: BLE001
    bad = str(e)
check("a break under 30 seconds is refused", bad is not None and "between 0.5 and 60" in bad, str(bad))

r = sched(vid, 2, db.now + timedelta(minutes=30))
nid = r["ids"][0]
check("schedule saves the night's break (2 min = 120 s)", night(nid)["break_secs"] == 120)
r0 = db.v("select dc_schedule_night(array[%s], %s, 'family', null, true, true, null)",
          (vid, db.v("select (now() + interval '2 days')::timestamp"),), uid=ADMIN)
check("the old call without a break still works and uses the setting (break_secs empty)",
      night(r0["ids"][0])["break_secs"] is None and db.v("select dc_set(n, 'dc_break_secs') from dc_nights n where id=%s", (r0["ids"][0],)) == 600)

db.now = to_dt(night(nid)["starts_at"]) - timedelta(minutes=5)
advance(nid)
join(nid, users, lat, lon)
db.now = to_dt(night(nid)["starts_at"])
advance(nid)
to_break(nid, users)
n = night(nid)
left = (to_dt(n["phase_ends_at"]) - db.now).total_seconds()
check("round 1 is followed by a 2-minute break", 118 <= left <= 121, f"{left} s")

stranger = make_users(1, "brkx")[0]
check("players can't change the break", db.v("select dc_set_break(%s, 5)", (nid,), uid=stranger)["reason"] == "not_allowed")
res = db.v("select dc_set_break(%s, 5)", (nid,), uid=ADMIN)
left2 = (to_dt(night(nid)["phase_ends_at"]) - db.now).total_seconds()
check("staff change it to 5 min during the break: the clock gains 3 minutes", res["ok"] and 298 <= left2 <= 301, f"{res} {left2}")
db.v("select dc_set_break(%s, 0.5)", (nid,), uid=ADMIN)
left3 = (to_dt(night(nid)["phase_ends_at"]) - db.now).total_seconds()
check("cutting it to 30 s during the break leaves 30 s (never under 5 s)", 28 <= left3 <= 31, f"{left3}")
check("out-of-range minutes are refused", db.v("select dc_set_break(%s, 90)", (nid,), uid=ADMIN)["reason"] == "range")
db.v("select dc_set_break(%s, null)", (nid,), uid=ADMIN)
check("null puts the night back on the setting", night(nid)["break_secs"] is None)
db.v("select dc_set_break(%s, 3)", (nid,), uid=ADMIN)

rid = db.v("insert into dc_nights (venue_id, market_id, starts_at, local_date, mode, room_code, no_charge, status, phase, "
           "phase_ends_at, created_by, parent_night_id, root_night_id) select venue_id, market_id, starts_at, local_date, mode, "
           "dc_new_room_code(), true, 'lobby', 'lobby', starts_at, created_by, id, id from dc_nights where id=%s returning id", (nid,))
check("a rematch keeps the night's break", night(rid)["break_secs"] == 180)
db.q("update dc_nights set status='cancelled', phase_ends_at=null where id in (%s, %s, %s)", (rid, nid, r0["ids"][0]))

print(f"\n{len(FAILS)} failed" if FAILS else "\nall checks passed")
sys.exit(len(FAILS))
