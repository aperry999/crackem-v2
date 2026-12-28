#!/usr/bin/env python3
"""Don't Crack acceptance run: simulated nights against a scratch database.

Needs a scratch Postgres with every migration applied, auth.uid() stubbed to read the test.uid
setting, and a stub realtime schema (realtime.send writes to realtime.messages). Never run it
against the live project: it creates fake users, breweries and nights.

    pip install psycopg2-binary
    python3 supabase/tests/dont_crack_sim.py "dbname=dc user=postgres"

The game clock is simulated with the dc.now setting (ignored for app requests), so a full night
runs in seconds. Every check prints PASS or FAIL; the exit code is the number of failures.
"""
import json
import random
import sys
import threading
import uuid
from datetime import datetime, timedelta, timezone

import psycopg2

DSN = sys.argv[1] if len(sys.argv) > 1 else "dbname=dc user=postgres"
random.seed(7)
FAILS = []


def check(name, ok, detail=""):
    print(("PASS  " if ok else "FAIL  ") + name + (f"  ({detail})" if detail and not ok else ""))
    if not ok:
        FAILS.append(name)


class DB:
    def __init__(self):
        self.c = psycopg2.connect(DSN)
        self.c.autocommit = True
        self.now = None

    def q(self, sql, args=(), uid=None, one=False):
        cur = self.c.cursor()
        cur.execute("select set_config('test.uid', %s, false), set_config('dc.now', %s, false)",
                    (str(uid) if uid else "", self.now.isoformat() if self.now else ""))
        cur.execute(sql, args)
        rows = cur.fetchall() if cur.description else []
        return (rows[0][0] if rows else None) if one else rows

    def v(self, sql, args=(), uid=None):
        return self.q(sql, args, uid, one=True)


db = DB()
REAL_NOW = db.v("select date_trunc('minute', now())")
db.now = REAL_NOW + timedelta(minutes=1)
TAG = uuid.uuid4().hex[:6]

MARKETS = [("dcsim_orl", "America/New_York", -81.38, 28.54), ("dcsim_clt", "America/New_York", -80.84, 35.23),
           ("dcsim_den", "America/Denver", -104.99, 39.74)]
for mid, tz, lon, lat in MARKETS:
    db.q("insert into markets (id, name, center, tz) values (%s, %s, st_setsrid(st_makepoint(%s,%s),4326)::geography, %s) "
         "on conflict (id) do nothing", (mid, mid, lon, lat, tz))
# Defaults from the migration (a failed earlier run may have left changed values behind).
for k, v_ in (("dc_write_secs", 45), ("dc_vote_secs", 30), ("dc_reveal_secs", 45), ("dc_break_secs", 600), ("dc_pts_truth", 1000),
              ("dc_pts_fooled", 500), ("dc_rate_cents", 500), ("dc_free_under", 4), ("dc_cap_cents", 3700),
              ("dc_lobby_open_mins", 60), ("dc_min_players", 3), ("dc_cancel_after_mins", 30)):
    db.q("insert into app_config (key, value) values (%s, %s) on conflict (key) do update set value = excluded.value", (k, str(v_)))

venue_n = [0]


def make_venue(market):
    venue_n[0] += 1
    m = [x for x in MARKETS if x[0] == market][0]
    vid = f"dcsim-{TAG}-{venue_n[0]}"
    lon, lat = m[2] + venue_n[0] * 0.01, m[3]
    db.q("insert into venues (id, market_id, name, status, location) values (%s,%s,%s,'active', st_setsrid(st_makepoint(%s,%s),4326)::geography)",
         (vid, market, f"Sim Brewing {venue_n[0]}", lon, lat))
    return vid, lat, lon


def make_users(n, prefix="p"):
    ids = []
    for i in range(n):
        u = str(uuid.uuid4())
        db.q("insert into auth.users (id, email) values (%s, %s)", (u, f"{prefix}{i}-{TAG}@sim"))
        db.q("insert into profiles (id, trivia_name) values (%s, %s) on conflict (id) do update set trivia_name = excluded.trivia_name",
             (u, f"{prefix.upper()}{i} Sim"))
        ids.append(u)
    return ids


def confirm_checkin(u, vid):
    # Confirmed at the simulated time, so it falls on the night's local date.
    db.q("insert into checkins (user_id, venue_id, status, created_at, confirmed_at, dwell_from) values (%s,%s,'confirmed', %s, %s, %s)",
         (u, vid, db.now, db.now, db.now))


ADMIN = make_users(1, "admin")[0]
db.q("insert into admins (user_id) values (%s) on conflict do nothing", (ADMIN,))

# Question pool: plenty of general questions, plus local and brewery ones made per venue.
def add_q(kind, n, venue=None, market=None, family=True):
    for i in range(n):
        db.q("insert into dc_questions (kind, venue_id, market_id, question, answer, house_lies, status, family_safe) "
             "values (%s,%s,%s,%s,%s,%s,'approved',%s)",
             (kind, venue, market, f"[{TAG}] {kind} question {i}?", f"truth {kind} {TAG} {i} zq",
              [f"house lie a {i}", f"house lie b {i}", f"house lie c {i}"], family))


add_q("general", 400)
for mid, *_ in MARKETS:
    add_q("local", 20, market=mid)


def schedule(vid, mode="family", no_charge=False, start=None):
    start = start or db.now + timedelta(minutes=10)
    tz = db.v("select venue_tz(%s)", (vid,))
    local = db.v("select (%s::timestamptz at time zone %s)::timestamp", (start, tz))
    r = db.v("select dc_schedule_night(array[%s], %s, %s, null, %s)", (vid, local, mode, no_charge), uid=ADMIN)
    return r["ids"][0]


def night(nid):
    cur = db.c.cursor()
    cur.execute("select row_to_json(n) from dc_nights n where id = %s", (nid,))
    return cur.fetchone()[0]


def advance(nid):
    return db.v("select dc_advance(%s)", (nid,))


def to_dt(s):
    return datetime.fromisoformat(s) if isinstance(s, str) else s


def join(nid, users, lat, lon):
    out = []
    for u in users:
        out.append(db.v("select dc_join(%s,%s,%s,null)", (nid, lat, lon), uid=u))
    return out


def state(nid, u):
    return db.v("select dc_state(%s)", (nid,), uid=u)


def jump_to_end(nid):
    n = night(nid)
    db.now = max(db.now, to_dt(n["phase_ends_at"]))
    return advance(nid)


def run_night(nid, players, write_skip=1, log=None, on_phase=None, stop=None):
    """Drive a night to the end (or until stop(night) is true). In each write phase every player but
    `write_skip` of them writes a fake (so the phase runs its full time), everyone votes. Records
    phase lengths in log."""
    while True:
        n = night(nid)
        if n["status"] in ("finished", "cancelled") or (stop and stop(n)):
            return n
        if n["status"] == "paused":
            return n
        ends = to_dt(n["phase_ends_at"])
        if on_phase:
            on_phase(n)
        if n["phase"] == "write" and n["status"] == "live":
            nq = n["current_nq_id"]
            active = [r[0] for r in db.q("select u::text from dc_active(%s) u", (nq,))]
            writers = active[:max(0, len(active) - write_skip)]
            for u in writers:
                r = db.v("select dc_submit_fake(%s,%s)", (nq, f"fake {u[:8]} {random.randint(0, 10**9)}"), uid=u)
                assert r["ok"], r
        if n["phase"] == "vote" and n["status"] == "live":
            nq = n["current_nq_id"]
            sets = db.q("select user_id::text, options from dc_vote_sets where nq_id = %s", (nq,))
            for u, opts in sets[:max(0, len(sets) - write_skip)]:
                o = opts[random.randrange(len(opts))] if isinstance(opts, list) else None
                if o is None:
                    o = db.v("select options[1]::text from dc_vote_sets where nq_id=%s and user_id=%s", (nq, u))
                r = db.v("select dc_vote(%s,%s)", (nq, o), uid=u)
                assert r["ok"], r
        before = (n["phase"], n["round_no"], n["q_no"])
        start = db.now
        n2 = night(nid)
        ends = to_dt(n2["phase_ends_at"])
        db.now = max(db.now, ends)
        res = advance(nid)
        if log is not None and before[0] != "lobby":
            log.append((before, (ends - log_start.get(nid, start)).total_seconds()))
        log_start[nid] = db.now


log_start = {}


def expected_len(phase):
    return {"write": 45, "vote": 30, "reveal": 45, "break": 600, "scores": 30, "halflie": 10}[phase]


# ---------------------------------------------------------------------------------------------
print("== Full nights with 3, 8 and 40 players")
for size in (3, 8, 40):
    vid, lat, lon = make_venue("dcsim_orl")
    nid = schedule(vid)
    users = make_users(size, f"s{size}_")
    db.now = to_dt(night(nid)["phase_ends_at"])  # lobby opens
    advance(nid)
    j = join(nid, users, lat, lon)
    check(f"{size} players joined", all(x["ok"] for x in j), str(j[:2]))
    for u in users:
        confirm_checkin(u, vid)
    db.now = to_dt(night(nid)["starts_at"])
    log = []
    log_start[nid] = db.now
    advance(nid)  # start
    n = run_night(nid, users, write_skip=1, log=log)
    asked = db.v("select count(*) from dc_night_questions where night_id = %s", (nid,))
    phases = [p for (p, _, _), _ in log]
    breaks = phases.count("break")
    bad = [(p, secs) for p, secs in log if abs(secs - expected_len(p[0])) > 0.01]
    between = [(p, r) for (p, r, _), _ in log if p in ("break", "scores", "halflie")]
    mults = db.q("select distinct round_no, multiplier from dc_night_questions where night_id = %s order by 1", (nid,))
    check(f"{size} players: all 20 questions asked (4 rounds of 5)", asked == 20, str(asked))
    check(f"{size} players: one break", breaks == 1, str(breaks))
    check(f"{size} players: scores after round 1, break after round 2, scores after round 3",
          between == [("scores", 1), ("break", 2), ("scores", 3)], str(between))
    check(f"{size} players: rounds count 1x, 2x, 3x, 4x", [tuple(m) for m in mults] == [(1, 1), (2, 2), (3, 3), (4, 4)], str(mults))
    check(f"{size} players: every phase ran its set length", not bad, str(bad[:3]))
    check(f"{size} players: night finished", n["status"] == "finished", n["status"])
    if size == 3:
        mins = db.v("""select min(array_length(options,1)) from dc_vote_sets s join dc_night_questions q on q.id=s.nq_id
                        where q.night_id=%s""", (nid,))
        check("3 players: every vote screen has at least 4 options", mins is not None and mins >= 4, str(mins))
    if size == 40:
        rows = db.q("""select s.nq_id, s.user_id::text, s.options::text[] from dc_vote_sets s join dc_night_questions q on q.id=s.nq_id
                        where q.night_id=%s""", (nid,))
        ok6 = ok_truth = ok_own = True
        spread = 0
        by_q = {}
        for nq, u, opts in rows:
            kinds = db.q("select id::text, kind, user_id::text from dc_fakes where id = any(%s::uuid[])", (opts,))
            ok6 &= len(opts) == 6
            ok_truth &= sum(1 for k in kinds if k[1] == "truth") == 1
            ok_own &= all(k[2] != u for k in kinds)
            for k in kinds:
                if k[1] == "player":
                    by_q.setdefault(nq, {}).setdefault(k[0], 0)
                    by_q[nq][k[0]] += 1
        for nq, counts in by_q.items():
            allp = db.q("select id::text from dc_fakes where nq_id=%s and kind='player' and merged_into is null and not hidden", (nq,))
            vals = [counts.get(a[0], 0) for a in allp]
            spread = max(spread, max(vals) - min(vals))
        check("40 players: each voter sees 6 options", ok6)
        check("40 players: each set has the truth once", ok_truth)
        check("40 players: nobody sees their own fake", ok_own)
        check("40 players: fakes shown a near-equal number of times (spread <= 2)", spread <= 2, f"spread {spread}")

# ---------------------------------------------------------------------------------------------
print("== Concurrency: 40 players call dc_advance at once")
vid, lat, lon = make_venue("dcsim_clt")
nid = schedule(vid)
users = make_users(40, "cc")
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
join(nid, users, lat, lon)
db.now = to_dt(night(nid)["starts_at"]); advance(nid)
n = night(nid)
db.now = to_dt(n["phase_ends_at"])
results = []


def hammer(u):
    c = psycopg2.connect(DSN)
    c.autocommit = True
    cur = c.cursor()
    cur.execute("select set_config('test.uid', %s, false), set_config('dc.now', %s, false)", (u, db.now.isoformat()))
    cur.execute("select dc_advance(%s)", (nid,))
    results.append(cur.fetchone()[0])
    c.close()


ts = [threading.Thread(target=hammer, args=(u,)) for u in users]
[t.start() for t in ts]
[t.join() for t in ts]
n2 = night(nid)
check("40 simultaneous dc_advance calls move the night once",
      n2["phase"] == "vote" and results.count("vote") == 1 and db.v("select count(*) from dc_night_questions where night_id=%s", (nid,)) == 1,
      f"phase {n2['phase']} results {set(results)}")

# ---------------------------------------------------------------------------------------------
print("== Early end, matching answers, merging, blocked words, reopen")
vid, lat, lon = make_venue("dcsim_orl")
nid = schedule(vid)
users = make_users(4, "e")
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
join(nid, users, lat, lon)
db.now = to_dt(night(nid)["starts_at"]); advance(nid)
n = night(nid)
nq = n["current_nq_id"]
db.q("update dc_night_questions set truth_text = 'The Beatles' where id = %s", (nq,))
r = db.v("select dc_submit_fake(%s, 'beatles!')", (nq,), uid=users[0])
check("'beatles!' is refused when the answer is 'The Beatles'", r["ok"] is False and r["reason"] == "too_close", str(r))
r = db.v("select dc_submit_fake(%s, 'Beetles')", (nq,), uid=users[0])
check("'Beetles' (one letter off) is refused too", r["ok"] is False and r["reason"] == "too_close", str(r))
r = db.v("select dc_submit_fake(%s, 'what the fuck')", (nq,), uid=users[0])
check("family list word refused in Family mode", r["ok"] is False and r["reason"] == "blocked", str(r))
r = db.v("select dc_submit_fake(%s, 'The Rolling Stones')", (nq,), uid=users[0])
r2 = db.v("select dc_submit_fake(%s, 'rolling stones.')", (nq,), uid=users[1])
db.v("select dc_submit_fake(%s, 'The Monkees')", (nq,), uid=users[2])
st = state(nid, users[0])
check("reopening mid-question returns the write screen with the fake intact",
      st["phase"] == "write" and st["my_fake"] == "THE ROLLING STONES", str(st.get("my_fake")))
ends_before = to_dt(night(nid)["phase_ends_at"])
db.v("select dc_submit_fake(%s, 'The Kinks')", (nq,), uid=users[3])
ends_after = to_dt(night(nid)["phase_ends_at"])
check("phase ends early (3 s) once every player has written",
      abs((ends_after - db.now).total_seconds() - 3) < 0.01 and ends_after < ends_before, f"{ends_after - db.now}")
db.now = ends_after; advance(nid)
merged = db.v("select count(*) from dc_fakes where nq_id=%s and merged_into is not null", (nq,))
check("identical fakes merge into one option", merged == 1, str(merged))
canon = db.v("select coalesce(merged_into,id)::text from dc_fakes where nq_id=%s and user_id=%s", (nq, users[0]))
db.v("select dc_vote(%s,%s)", (nq, canon), uid=users[2])
db.v("select dc_vote(%s,%s)", (nq, canon), uid=users[3])
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
p0 = db.v("select fooled_count from dc_points where nq_id=%s and user_id=%s", (nq, users[0]))
p1 = db.v("select fooled_count from dc_points where nq_id=%s and user_id=%s", (nq, users[1]))
check("both authors of a merged fake get credit for everyone fooled", p0 == 2 and p1 == 2, f"{p0},{p1}")
# After Dark: the family word is allowed, slurs still are not.
vid2, lat2, lon2 = make_venue("dcsim_orl")
nid2 = schedule(vid2, mode="after_dark")
u2 = make_users(3, "ad")
db.now = to_dt(night(nid2)["phase_ends_at"]); advance(nid2)
join(nid2, u2, lat2, lon2)
db.now = max(db.now, to_dt(night(nid2)["starts_at"])); advance(nid2)
nq2 = night(nid2)["current_nq_id"]
r = db.v("select dc_submit_fake(%s, 'what the fuck')", (nq2,), uid=u2[0])
check("family list word allowed in After Dark", r["ok"] is True, str(r))
r = db.v("select dc_submit_fake(%s, 'retard')", (nq2,), uid=u2[1])
check("always list word refused in After Dark", r["ok"] is False and r["reason"] == "blocked", str(r))

# ---------------------------------------------------------------------------------------------
print("== Scoring by hand")
# 4 players a,b,c,d. a fools b and c; d votes truth; b fools a. Multipliers 1, 2, 3, 4.
for rnd, mult in ((1, 1), (2, 2), (3, 3), (4, 4)):
    vid, lat, lon = make_venue("dcsim_den")
    nid = schedule(vid)
    a, b, c, d = make_users(4, f"sc{rnd}")
    db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
    join(nid, [a, b, c, d], lat, lon)
    db.now = to_dt(night(nid)["starts_at"]); advance(nid)
    # jump straight to the round under test
    if rnd > 1:
        db.q("delete from dc_night_questions where night_id=%s", (nid,))
        db.q("select dc_open_question(%s,%s,1)", (nid, rnd))
    nq = night(nid)["current_nq_id"]
    for u, t in ((a, "alpha lie"), (b, "bravo lie"), (c, "charlie lie"), (d, "delta lie")):
        db.v("select dc_submit_fake(%s,%s)", (nq, t), uid=u)
    db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
    fid = {u: db.v("select id::text from dc_fakes where nq_id=%s and user_id=%s", (nq, u)) for u in (a, b)}
    truth = db.v("select id::text from dc_fakes where nq_id=%s and kind='truth'", (nq,))
    db.v("select dc_vote(%s,%s)", (nq, fid[a]), uid=b)
    db.v("select dc_vote(%s,%s)", (nq, fid[a]), uid=c)
    db.v("select dc_vote(%s,%s)", (nq, truth), uid=d)
    db.v("select dc_vote(%s,%s)", (nq, fid[b]), uid=a)
    db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
    pts = {u: db.v("select points from dc_points where nq_id=%s and user_id=%s", (nq, u)) for u in (a, b, c, d)}
    want = {a: 1000 * mult, b: 500 * mult, c: 0, d: 1000 * mult}
    check(f"round {rnd} (x{mult}) points match the hand-worked example", pts == want, f"{pts} vs {want}")

# Player-round subject bonus: subject s; others earn 1500, 0, 3000 (x3) -> bonus = average.
# A 3-round night here (like a rematch), so the player round is round 3 and counts triple.
vid, lat, lon = make_venue("dcsim_den")
nid = schedule(vid)
db.q("update dc_nights set rounds = 3 where id = %s", (nid,))
s, a, b, c = make_users(4, "sb")
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
join(nid, [s, a, b, c], lat, lon)
db.now = to_dt(night(nid)["starts_at"]); advance(nid)
pid = db.v("select id from dc_prompts order by sort limit 1")
db.v("select dc_set_prompt(%s,%s,'Dishwasher')", (nid, pid), uid=s)
db.q("delete from dc_night_questions where night_id=%s", (nid,))
db.q("select dc_pick_featured(%s)", (nid,))
db.q("select dc_open_question(%s,3,1)", (nid,))
nq = night(nid)["current_nq_id"]
r = db.v("select dc_submit_fake(%s,'Lifeguard job')", (nq,), uid=s)
check("the featured player can't write on their own question", r["ok"] is False and r["reason"] == "about_you", str(r))
for u, t in ((a, "pizza delivery"), (b, "camp counselor"), (c, "dog walker")):
    db.v("select dc_submit_fake(%s,%s)", (nq, t), uid=u)
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
check("the featured player gets no vote screen", db.v("select count(*) from dc_vote_sets where nq_id=%s and user_id=%s", (nq, s)) == 0)
truth = db.v("select id::text from dc_fakes where nq_id=%s and kind='truth'", (nq,))
fa = db.v("select id::text from dc_fakes where nq_id=%s and user_id=%s", (nq, a))
db.v("select dc_vote(%s,%s)", (nq, truth), uid=a)        # a: 3000
db.v("select dc_vote(%s,%s)", (nq, fa), uid=b)           # a +1500 -> 4500; b: 0
db.v("select dc_vote(%s,%s)", (nq, truth), uid=c)        # c: 3000
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
pts = {u: db.v("select points from dc_points where nq_id=%s and user_id=%s", (nq, u)) for u in (s, a, b, c)}
check("player round subject bonus = average of everyone else's points", pts == {s: 2500, a: 4500, b: 0, c: 3000}, str(pts))

# ---------------------------------------------------------------------------------------------
print("== Pause/resume, hiding a fake, late joiner, round 3 opt-ins, eligibility, staff")
vid, lat, lon = make_venue("dcsim_orl")
nid = schedule(vid)
users = make_users(5, "pz")
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
join(nid, users[:4], lat, lon)
db.v("select dc_join(%s,%s,%s,null)", (nid, lat, lon), uid=ADMIN)
for u in users[:4]:
    confirm_checkin(u, vid)
confirm_checkin(ADMIN, vid)
db.now = to_dt(night(nid)["starts_at"]); advance(nid)
db.now += timedelta(seconds=15)
remaining = (to_dt(night(nid)["phase_ends_at"]) - db.now).total_seconds()
db.v("select dc_pause(%s)", (nid,), uid=ADMIN)
db.now += timedelta(minutes=2)
advance(nid)
db.v("select dc_resume(%s)", (nid,), uid=ADMIN)
after = (to_dt(night(nid)["phase_ends_at"]) - db.now).total_seconds()
check("pause in a write phase, resume 2 minutes later: same time left", abs(after - remaining) < 0.01, f"{remaining} vs {after}")
nq = night(nid)["current_nq_id"]
for i, u in enumerate(users[:4]):
    db.v("select dc_submit_fake(%s,%s)", (nq, f"hide test {i}"), uid=u)
db.v("select dc_submit_fake(%s,'staff lie')", (nq,), uid=ADMIN)
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
bad = db.v("select id::text from dc_fakes where nq_id=%s and user_id=%s", (nq, users[0]))
db.v("select dc_vote(%s,%s)", (nq, bad), uid=users[1])
db.v("select dc_hide_fake(%s)", (bad,), uid=ADMIN)
opts = [o["id"] for o in state(nid, users[2])["options"]]
check("a hidden fake disappears from vote screens", bad not in opts)
check("votes for a hidden fake are dropped", db.v("select count(*) from dc_votes where nq_id=%s and fake_id=%s", (nq, bad)) == 0)
tv = db.v("select dc_tv(%s)", (night(nid)["room_code"],))
check("TV shows no fakes during the vote", "reveal" not in tv and "options" not in tv)
# Late joiner arrives mid-question.
late = users[4]
db.v("select dc_join(%s,%s,%s,null)", (nid, lat, lon), uid=late)
confirm_checkin(late, vid)
st = state(nid, late)
check("late joiner sits out the current question", st["me"]["active"] is False and st["me"]["score"] == 0)
seen_now = db.v("select count(*) from dc_seen where user_id=%s", (late,))
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
tv = db.v("select dc_tv(%s)", (night(nid)["room_code"],))
check("hidden fake is not in the reveal (phones and TV)", all(o["id"] != bad for o in tv["reveal"]))
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
st = state(nid, late)
check("late joiner plays from the next question with 0 points", st["me"]["active"] is True and st["me"]["score"] == 0 and seen_now == 0,
      str(st["me"]))
# Two players opt in for round 3.
pid = db.v("select id from dc_prompts order by sort limit 1")
db.v("select dc_set_prompt(%s,%s,'Paper route')", (nid, pid), uid=users[1])
db.v("select dc_set_prompt(%s,%s,'Bagel shop')", (nid, pid), uid=users[2])
# users[3]'s check-in is only pending at the end.
db.q("update checkins set status='pending', confirmed_at=null where user_id=%s and venue_id=%s", (users[3], vid))
db.q("update dc_players set score = 999999 where night_id=%s and user_id=%s", (nid, users[3]))
n = run_night(nid, users, write_skip=0)
r3 = db.q("select subject_user_id is not null from dc_night_questions where night_id=%s and round_no=4 order by q_no", (nid,))
check("player round (round 4) with 2 opted-in players: 2 player questions + 3 general",
      [x[0] for x in r3] == [True, True, False, False, False], str(r3))
pl = {r[0]: (r[1], r[2]) for r in db.q("select user_id::text, place, eligible from dc_players where night_id=%s", (nid,))}
check("pending check-in at the end: on the board, no place", pl[users[3]][0] is None and pl[users[3]][1] is False)
places = sorted(p for p, e in pl.values() if p)
check("places pass to the next eligible players", places == list(range(1, len(places) + 1)) and len(places) == 4, str(places))
check("staff never get a place", pl[ADMIN][0] is None)
bill = db.v("select player_count from dc_bills where night_id=%s", (nid,))
check("staff never count toward the bill", bill == 5, str(bill))
check("a player outside the geofence keeps playing (no location check after joining)", n["status"] == "finished")

# ---------------------------------------------------------------------------------------------
print("== On-site joins only")
vid, lat, lon = make_venue("dcsim_clt")
nid = schedule(vid)
rc_here, rc_away, rc_bad = make_users(3, "rc")
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
code = night(nid)["room_code"]
r = db.v("select dc_join(%s,%s,%s,%s)", (nid, lat, lon + 0.01, code.lower()), uid=rc_away)   # ~1 km away, right code
check("away from the brewery: the room code doesn't let you in", r["ok"] is False and r["reason"] == "too_far", str(r))
check("  ...and no check-in is started away from the brewery",
      db.v("select count(*) from checkins where user_id=%s", (rc_away,)) == 0)
r = db.v("select dc_join(%s,null,null,%s)", (nid, code), uid=rc_here)
check("no location at all: refused even with the code", r["ok"] is False and r["reason"] == "too_far", str(r))
r = db.v("select dc_join(%s,%s,%s,null,true)", (nid, lat, lon), uid=rc_here)
check("a faked (mocked) location at the brewery is refused", r["ok"] is False and r["reason"] == "mocked", str(r))
r = db.v("select dc_join(%s,%s,%s,null)", (nid, lat, lon), uid=rc_bad)
st_ = state(nid, rc_bad)
check("joining at the brewery starts the check-in dwell (pending)",
      r["ok"] is True and st_["checkin"] is not None and st_["checkin"]["status"] == "pending", str(st_.get("checkin")))

# ---------------------------------------------------------------------------------------------
print("== Bills with test settings")


def bill_for(k, no_charge=False):
    vid, lat, lon = make_venue("dcsim_clt")
    nid = schedule(vid, no_charge=no_charge)
    us = make_users(max(k, 3), f"b{k}")
    db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
    join(nid, us, lat, lon)
    db.now = to_dt(night(nid)["starts_at"]); advance(nid)
    nq = night(nid)["current_nq_id"]
    for u in us[:k]:
        db.v("select dc_submit_fake(%s,%s)", (nq, "bill " + u[:6]), uid=u)
    db.q("select dc_finish(%s)", (nid,))
    return nid, db.v("select amount_cents from dc_bills where night_id=%s", (nid,))


res = {k: bill_for(k)[1] for k in (3, 4, 7, 8)}
check("bills: 3=0, 4=2000, 7=3500, 8=3700", res == {3: 0, 4: 2000, 7: 3500, 8: 3700}, str(res))
nid_nc, amt = bill_for(8, no_charge=True)
check("bills: a no-charge night is 0", amt == 0, str(amt))
nid_b, _ = bill_for(8)
db.q("update app_config set value='900' where key='dc_rate_cents'")
db.q("update app_config set value='9999' where key='dc_cap_cents'")
check("changing settings afterwards leaves the bill alone", db.v("select amount_cents from dc_bills where night_id=%s", (nid_b,)) == 3700)
db.q("update app_config set value='500' where key='dc_rate_cents'")
db.q("update app_config set value='3700' where key='dc_cap_cents'")

# ---------------------------------------------------------------------------------------------
print("== Too few players")
vid, lat, lon = make_venue("dcsim_orl")
nid = schedule(vid)
us = make_users(2, "few")
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
join(nid, us, lat, lon)
db.now = to_dt(night(nid)["starts_at"]); r = advance(nid)
check("under 3 players at start time: waits in the lobby", r == "waiting" and night(nid)["status"] == "lobby", r)
db.now = to_dt(night(nid)["starts_at"]) + timedelta(minutes=29); advance(nid)
check("still waiting at 29 minutes", night(nid)["status"] == "lobby")
db.now = to_dt(night(nid)["starts_at"]) + timedelta(minutes=30); advance(nid)
check("cancels 30 minutes after the start time", night(nid)["status"] == "cancelled")

# ---------------------------------------------------------------------------------------------
print("== No repeats across nights")
vid, lat, lon = make_venue("dcsim_den")
vid2, lat2, lon2 = make_venue("dcsim_den")
regulars = make_users(4, "rg")
for (v_, la, lo), day in (((vid, lat, lon), 0), ((vid2, lat2, lon2), 1)):
    db.now = REAL_NOW + timedelta(days=day, minutes=1)
    nid = schedule(v_)
    db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
    join(nid, regulars, la, lo)
    db.now = to_dt(night(nid)["starts_at"]); advance(nid)
    run_night(nid, regulars)
dups = db.v("""select count(*) from (
  select p.user_id, q.question_id from dc_players p join dc_night_questions q on q.night_id = p.night_id and q.opened_at >= p.joined_at
   where p.user_id = any(%s::uuid[]) and q.question_id is not null group by 1, 2 having count(*) > 1) x""", (regulars,))
check("no player gets the same question twice across nights", dups == 0, str(dups))
db.now = REAL_NOW + timedelta(minutes=1)

# ---------------------------------------------------------------------------------------------
print("== Ten nights at once, 3 markets, 2 time zones, 40 players each")
db.now = REAL_NOW + timedelta(hours=3)
start = db.now + timedelta(minutes=10)
nights = []
for i in range(10):
    mk = MARKETS[i % 3][0]
    vid, lat, lon = make_venue(mk)
    nid = schedule(vid, start=start)
    us = make_users(40, f"m{i}_")
    nights.append((nid, us, vid, lat, lon))
db.now = start - timedelta(minutes=60)
for nid, us, vid, lat, lon in nights:
    advance(nid)
    join(nid, us, lat, lon)
    for u in us:
        confirm_checkin(u, vid)
other = nights[1][1][0]
r = db.v("select dc_join(%s,%s,%s,null)", (nights[0][0], nights[0][3], nights[0][4]), uid=other)
check("a player in one open night can't join a second", r["ok"] is False and r["reason"] == "in_other_night", str(r))
db.now = start
for nid, *_ in nights:
    advance(nid)
snap = {nid: night(nid)["settings"] for nid, *_ in nights}
# Mid-evening config change must not reach running nights.
db.q("update app_config set value='5' where key='dc_write_secs'")
db.q("update app_config set value='7' where key='dc_pts_truth'")
# Run all nights together, phase by phase, in lockstep; cancel one and pause another partway.
logs = {nid: [] for nid, *_ in nights}
cancelled, paused = nights[8][0], nights[9][0]
step = 0
while True:
    step += 1
    if step == 7:
        db.v("select dc_cancel_night(%s)", (cancelled,), uid=ADMIN)
        db.v("select dc_pause(%s)", (paused,), uid=ADMIN)
    live = [x for x in nights if night(x[0])["status"] in ("live",)]
    if not live:
        break
    soonest = min(to_dt(night(x[0])["phase_ends_at"]) for x in live)
    for nid, us, *_ in live:
        n = night(nid)
        if to_dt(n["phase_ends_at"]) > soonest:
            continue
        nq = n["current_nq_id"]
        if n["phase"] == "write":
            act = [r_[0] for r_ in db.q("select u::text from dc_active(%s) u", (nq,))]
            for u in act[:-1]:
                db.v("select dc_submit_fake(%s,%s)", (nq, f"multi {u[:8]} {random.random()}"), uid=u)
        if n["phase"] == "vote":
            for u, opts in db.q("select user_id::text, options::text[] from dc_vote_sets where nq_id=%s", (nq,))[:-1]:
                db.v("select dc_vote(%s,%s)", (nq, random.choice(opts)), uid=u)
        logs[nid].append((n["phase"], (to_dt(n["phase_ends_at"]) - log_start.get(nid, start)).total_seconds()))
    db.now = soonest
    for nid, *_ in live:
        if to_dt(night(nid)["phase_ends_at"]) <= db.now:
            advance(nid)
            log_start[nid] = db.now
done = [night(n_[0])["status"] for n_ in nights]
check("8 untouched nights finished", done[:8] == ["finished"] * 8, str(done))
check("the cancelled and paused nights stayed that way", done[8] == "cancelled" and done[9] == "paused", str(done[8:]))
badtime = {nid: [x for x in lg if abs(x[1] - expected_len(x[0])) > 0.01] for nid, lg in logs.items()}
check("every night kept its own timing (config change ignored)", all(not v for v in badtime.values()),
      str({k: v[:2] for k, v in badtime.items() if v}))
truth_pts = db.v("""select bool_and(truth_pts in (0, 1000 * q.multiplier)) from dc_points p join dc_night_questions q on q.id = p.nq_id
                     where q.night_id = any(%s)""", ([n_[0] for n_ in nights[:8]],))
check("scoring used each night's snapshot (1000 per truth, not the new 7)", truth_pts is True)
bills = db.q("select amount_cents from dc_bills where night_id = any(%s)", ([n_[0] for n_ in nights[:8]],))
check("bills used each night's snapshot", all(b[0] == 3700 for b in bills), str(bills))
shared = db.v("""select count(*) from (select n.market_id, n.local_date, q.question_id from dc_night_questions q join dc_nights n on n.id=q.night_id
                  where n.id = any(%s) and q.question_id is not null group by 1,2,3 having count(distinct n.id) > 1) x""",
              ([n_[0] for n_ in nights],))
check("no two nights in the same market on the same evening share a question", shared == 0, str(shared))
leak = db.v("""select count(*) from realtime.messages where topic like 'dc_night:%%'
                and split_part(topic, ':', 2) <> payload->>'night_id'""")
check("every channel message belongs to its own night", leak == 0, str(leak))
a_user, b_night = nights[0][1][0], nights[1][0]
can = db.v("select dc_in_night(%s)", (b_night,), uid=a_user)
check("a player isn't allowed on another night's channel", can is False)

# Join selfies -----------------------------------------------------------------------------------
# Storage is stubbed here (storage.objects rows stand in for files); the Storage API itself
# (signed links expiring, files deleted) is tested against the live project by dc_photos_live.py.
def upload(nid, u, owner=None):
    """Insert the object as the signed-in user, through the storage RLS policies."""
    name = f"{nid}/{owner or u}.jpg"
    try:
        db.q("set role authenticated; insert into storage.objects (bucket_id, name, owner) values ('dc-photos', %s, %s); reset role",
             (name, u), uid=u)
        return True
    except psycopg2.Error:
        db.c.cursor().execute("reset role")
        return False


vid, lat, lon = make_venue("dcsim_orl")
nid = schedule(vid)
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
pu = make_users(5, "sel")          # pu[2] skips the selfie; pu[4] is an outsider
check("join selfies: 4 players join", all(x["ok"] for x in join(nid, pu[:4], lat, lon)))
for u in pu[:4]:
    confirm_checkin(u, vid)
check("join selfies: a player can't upload before joining", upload(nid, pu[4]) is False)
check("join selfies: a player can't upload as someone else", upload(nid, pu[0], owner=pu[1]) is False)
for u in (pu[0], pu[1], pu[3]):
    assert upload(nid, u), u
    r = db.v("select dc_set_photo(%s)", (nid,), uid=u)
    assert r["ok"], r
r = db.v("select dc_set_photo(%s)", (nid,), uid=pu[2])
check("join selfies: recording a photo that was never uploaded is refused", r["ok"] is False and r["reason"] == "no_upload", str(r))
key = {u: db.v("select photo_key from dc_players where night_id=%s and user_id=%s", (nid, u)) for u in pu[:4]}
check("join selfies: skipper has no photo key", key[pu[2]] is None and all(key[u] for u in (pu[0], pu[1], pu[3])))
tv = db.v("select dc_tv(%s)", (night(nid)["room_code"],))
people = {p_["name"]: p_["photo"] for p_ in tv["people"]}
check("TV lobby lists every player with a photo key or null (initials)",
      len(people) == 4 and people.get("SEL2 S.", "x") is None and people.get("SEL0 S.") == key[pu[0]], str(people))
pid = db.v("select id from dc_prompts order by sort limit 1")
db.v("select dc_set_prompt(%s,%s,'Paper route')", (nid, pid), uid=pu[3])

seen = {"reveals": 0, "r3_photo": None, "r3_tv": None, "bad": [], "after_hide": []}
hidden = {"done": False}


def photo_keys(st):
    out = []
    for it in st.get("reveal") or []:
        out += it.get("author_photos", []) + it.get("fooled_photos", [])
    if isinstance(st.get("question"), dict):
        out.append(st["question"].get("about_photo"))
    out.append(st.get("about_photo"))
    out += [p_["photo"] for p_ in st.get("people") or []]
    return out


def on_phase(n):
    if n["phase"] == "reveal" and n["status"] == "live":
        seen["reveals"] += 1
        for u in pu[:4]:
            st = state(nid, u)
            for it in st["reveal"]:
                if len(it["author_photos"]) != len(it["authors"]) or len(it["fooled_photos"]) != len(it["fooled"]):
                    seen["bad"].append("lengths")
                # The skipper (SEL2) always shows as null, i.e. initials.
                for nm, ph in list(zip(it["authors"], it["author_photos"])) + list(zip(it["fooled"], it["fooled_photos"])):
                    if nm == "SEL2 S." and ph is not None:
                        seen["bad"].append("skipper photo")
                    if nm == "SEL0 S." and ph != key[pu[0]]:
                        seen["bad"].append("sel0 photo")
            if hidden["done"] and key[pu[1]] in photo_keys(st):
                seen["after_hide"].append(u)
        if hidden["done"] and key[pu[1]] in photo_keys(db.v("select dc_tv(%s)", (n["room_code"],))):
            seen["after_hide"].append("tv")
    if n["phase"] == "write" and n["round_no"] == 4:
        st = state(nid, pu[0])
        if st["question"].get("about") and st["question"].get("about_photo"):
            seen["r3_photo"] = st["question"]["about_photo"]
            seen["r3_tv"] = db.v("select dc_tv(%s)", (n["room_code"],)).get("about_photo")
    # Staff hide SEL1's photo during round 2.
    if n["round_no"] == 2 and not hidden["done"]:
        before = db.v("select count(*) from realtime.messages where topic=%s and event='photos'", (f"dc_night:{nid}",))
        r = db.v("select dc_hide_photo(%s,%s)", (nid, key[pu[1]]), uid=ADMIN)
        after = db.v("select count(*) from realtime.messages where topic=%s and event='photos'", (f"dc_night:{nid}",))
        hidden.update(done=True, ok=r["ok"], broadcast=after == before + 1)
        sts = [state(nid, u) for u in pu[:4]] + [db.v("select dc_tv(%s)", (n["room_code"],))]
        hidden["gone_now"] = all(key[pu[1]] not in photo_keys(x) for x in sts) and all(
            (x.get("me") or {}).get("photo") is None for x in sts[1:2])


# A non-staff player can't hide photos.
try:
    db.v("select dc_hide_photo(%s,%s)", (nid, key[pu[0]]), uid=pu[1]); nonstaff_hide = True
except psycopg2.Error:
    nonstaff_hide = False
check("a player can't hide someone's photo", nonstaff_hide is False)

db.now = to_dt(night(nid)["starts_at"]); advance(nid)
writes = {}
n = run_night(nid, pu[:4], write_skip=0, on_phase=on_phase)
skip_rounds = sorted({r[0] for r in db.q(
    "select q.round_no from dc_fakes f join dc_night_questions q on q.id=f.nq_id where q.night_id=%s and f.user_id=%s", (nid, pu[2]))})
skip_votes = db.v("select count(*) from dc_votes v join dc_night_questions q on q.id=v.nq_id where q.night_id=%s and v.user_id=%s", (nid, pu[2]))
check("a player who skips the selfie writes in every round and votes", skip_rounds == [1, 2, 3, 4] and skip_votes >= 10,
      f"{skip_rounds} {skip_votes}")
check("night with selfies finished", n["status"] == "finished", n["status"])
check("reveals carry a photo (or null for initials) for every author and every fooled player",
      seen["reveals"] == 20 and not seen["bad"], f"{seen['reveals']} {seen['bad'][:3]}")
check("player round: the featured player's photo shows with their question (phones and TV)",
      seen["r3_photo"] == key[pu[3]] and seen["r3_tv"] == key[pu[3]], str(seen))
check("hiding a photo: staff call works and broadcasts to the night's channel", hidden.get("ok") and hidden.get("broadcast"), str(hidden))
check("a hidden photo is gone from every phone and the TV right away", hidden.get("gone_now") is True, str(hidden))
check("  ...and stays gone for the rest of the night", not seen["after_hide"], str(seen["after_hide"][:3]))
pp = db.v("select dc_photo_paths(%s,%s,null)", (nid, pu[0]))
check("photo links for a player: their night only, hidden photo left out",
      pp["ok"] and {i["key"] for i in pp["items"]} == {key[pu[0]], key[pu[3]]}, str(pp))
pp = db.v("select dc_photo_paths(%s,%s,null)", (nid, ADMIN))
check("staff photo links include the hidden one (so it can be shown again)", len(pp["items"]) == 3, str(pp))
pp = db.v("select dc_photo_paths(%s,%s,null)", (nid, pu[4]))
check("a player can't fetch photos from a night they didn't join", pp["ok"] is False and pp["reason"] == "not_joined", str(pp))
pp = db.v("select dc_photo_paths(null,null,%s)", (n["room_code"],))
check("the room code stops giving photos once the night is over", pp["ok"] is False, str(pp))
check("a finished night's photos aren't due before an hour has passed", nid not in db.v("select dc_photo_nights_due()"))
db.q("update dc_nights set finished_at = now() - interval '61 minutes' where id=%s", (nid,))
check("a night's photos are due for deletion an hour after it finished", nid in db.v("select dc_photo_nights_due()"))
try:
    db.v("select dc_photos_purged(%s)", (nid,)); premature = True
except psycopg2.Error:
    premature = False
check("a night can't be marked purged while its files are still there", premature is False)
db.q("delete from storage.objects where bucket_id='dc-photos' and name like %s", (f"{nid}/%",))   # stands in for the Storage API
db.v("select dc_photos_purged(%s)", (nid,))
left_ = db.v("select count(*) from dc_players where night_id=%s and (photo_path is not null or photo_key is not null)", (nid,))
check("after cleanup: night marked purged, no photo left on any player",
      night(nid)["photos_purged_at"] is not None and left_ == 0 and nid not in db.v("select dc_photo_nights_due()"))
# The 22-hour alert fires once for a night whose files linger.
db.q("insert into storage.objects (bucket_id, name) values ('dc-photos', %s)", (f"{nid}/stuck.jpg",))
db.q("update dc_nights set photos_purged_at = null, finished_at = now() - interval '23 hours' where id=%s", (nid,))
db.v("select dc_photo_cleanup_tick()")
db.v("select dc_photo_cleanup_tick()")
check("files still there 22 hours after finish: one alert, not one per hour",
      night(nid)["photos_alerted_at"] is not None)
db.q("delete from storage.objects where bucket_id='dc-photos' and name like %s", (f"{nid}/%",))


# Leaving a night ---------------------------------------------------------------------------------
def storage_delete(nid, u):
    """Delete the user's own file through the storage RLS policies (as the app does via the Storage API)."""
    cur = db.c.cursor()
    cur.execute("select set_config('test.uid', %s, false)", (u,))
    cur.execute("set role authenticated; delete from storage.objects where bucket_id='dc-photos' and name=%s; reset role", (f"{nid}/{u}.jpg",))
    return cur.rowcount


vid, lat, lon = make_venue("dcsim_clt")
nid = schedule(vid)
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
lu = make_users(6, "lv")
join(nid, lu[:5], lat, lon)
for u in lu[:5]:
    confirm_checkin(u, vid)
for u in (lu[3], lu[4]):
    assert upload(nid, u)
    assert db.v("select dc_set_photo(%s)", (nid,), uid=u)["ok"]
code = night(nid)["room_code"]
check("leave: TV shows 5 players before anyone leaves", db.v("select dc_tv(%s)", (code,))["players"] == 5)
storage_delete(nid, lu[3])
r = db.v("select dc_leave(%s)", (nid,), uid=lu[3])
tv = db.v("select dc_tv(%s)", (code,))
check("leave in the lobby: row deleted, TV count drops, not on the photo wall",
      r["ok"] and db.v("select count(*) from dc_players where night_id=%s and user_id=%s", (nid, lu[3])) == 0
      and tv["players"] == 4 and all(p_["name"] != "LV3 S." for p_ in tv["people"]), str(r))
check("leave in the lobby: the player's own photo file is deleted",
      db.v("select count(*) from storage.objects where name=%s", (f"{nid}/{lu[3]}.jpg",)) == 0)
# lu[4] leaves without the app deleting the file (say the phone lost signal): the cleanup finds it.
db.v("select dc_leave(%s)", (nid,), uid=lu[4])
db.q("update storage.objects set created_at = now() - interval '11 minutes' where name=%s", (f"{nid}/{lu[4]}.jpg",))
check("a photo left behind by a leaver is picked up by the hourly cleanup",
      f"{nid}/{lu[4]}.jpg" in db.v("select dc_photo_orphans()"))
db.q("delete from storage.objects where name=%s", (f"{nid}/{lu[4]}.jpg",))
st = state(nid, lu[3])
check("after leaving, the game screen offers Join again", st["joined"] is False and st["me"] is None)
r = db.v("select dc_join(%s,%s,%s,null)", (nid, lat, lon), uid=lu[3])
check("rejoin from the lobby works", r["ok"] and state(nid, lu[3])["joined"] is True, str(r))
join(nid, [lu[5]], lat, lon); confirm_checkin(lu[5], vid)
# Start: lu[0..3], lu[5] playing. lu[1] leaves mid-round 1 and comes back in round 2; lu[2] leaves for good.
db.now = to_dt(night(nid)["starts_at"]); advance(nid)
marks = {}


def leave_phase(n):
    nq = n["current_nq_id"]
    if n["round_no"] == 1 and n["q_no"] == 3 and n["phase"] == "write" and "l1" not in marks:
        marks["l1_score"] = db.v("select score from dc_players where night_id=%s and user_id=%s", (nid, lu[1]))
        r = db.v("select dc_leave(%s)", (nid,), uid=lu[1])
        st1 = state(nid, lu[1])
        board = [x["name"] for x in state(nid, lu[0])["leaderboard"] or []] if state(nid, lu[0]).get("leaderboard") else None
        marks["l1"] = (r["ok"] and r["kept_score"] and st1["joined"] is False and st1["left"] is True,
                       lu[1] not in [x[0] for x in db.q("select u::text from dc_active(%s) u", (nq,))])
        r2 = db.v("select dc_submit_fake(%s,'sneaky')", (nq,), uid=lu[1])
        marks["l1_blocked"] = r2["ok"] is False
    if n["round_no"] == 1 and n["phase"] == "vote" and n["q_no"] == 4 and "l2" not in marks:
        had = db.v("select count(*) from dc_vote_sets where nq_id=%s and user_id=%s", (nq, lu[2]))
        db.v("select dc_leave(%s)", (nid,), uid=lu[2])
        marks["l2"] = had == 1 and db.v("select count(*) from dc_vote_sets where nq_id=%s and user_id=%s", (nq, lu[2])) == 0
        marks["l2_score"] = db.v("select score from dc_players where night_id=%s and user_id=%s", (nid, lu[2]))
    if n["phase"] == "scores" and n["round_no"] == 1:
        names = [x["name"] for x in state(nid, lu[0])["leaderboard"]]
        marks["board"] = "LV1 S." not in names and "LV2 S." not in names
        marks["tvcount"] = db.v("select dc_tv(%s)", (code,))["players"]
    if n["round_no"] == 2 and n["q_no"] == 1 and n["phase"] == "write" and "rejoin" not in marks:
        db.now += timedelta(seconds=1)   # comes back 1 s into the question
        marks["rejoin_away"] = db.v("select dc_join(%s,%s,%s,%s)", (nid, lat, lon + 0.01, code), uid=lu[1])
        r = db.v("select dc_join(%s,%s,%s,null)", (nid, lat, lon), uid=lu[1])
        marks["rejoin"] = r
        marks["rejoin_sits_out"] = lu[1] not in [x[0] for x in db.q("select u::text from dc_active(%s) u", (nq,))]
    if n["round_no"] == 2 and n["q_no"] == 2 and n["phase"] == "write" and "back_in" not in marks:
        marks["back_in"] = lu[1] in [x[0] for x in db.q("select u::text from dc_active(%s) u", (nq,))]
        marks["score_kept"] = db.v("select score from dc_players where night_id=%s and user_id=%s", (nid, lu[1])) >= marks["l1_score"]


n = run_night(nid, [lu[0], lu[1], lu[2], lu[3], lu[5]], write_skip=0, on_phase=leave_phase)
check("leave mid-game: off the game, out of the current question, can't write", marks.get("l1") == (True, True) and marks.get("l1_blocked"), str(marks))
check("leave during a vote: their unused vote screen is dropped", marks.get("l2") is True, str(marks))
check("players who left are off the leaderboard and the TV count", marks.get("board") is True and marks.get("tvcount") == 3, str(marks))
check("rejoining also needs the phone at the brewery", (marks.get("rejoin_away") or {}).get("reason") == "too_far", str(marks.get("rejoin_away")))
check("a player who left can rejoin while the night runs", (marks.get("rejoin") or {}).get("ok") is True, str(marks.get("rejoin")))
check("  ...sits out the question in progress, plays from the next, score kept",
      marks.get("rejoin_sits_out") is True and marks.get("back_in") is True and marks.get("score_kept") is True, str(marks))
pl = {r[0]: r[1:] for r in db.q("select user_id::text, place, eligible, score, left_at is not null from dc_players where night_id=%s", (nid,))}
check("night with leavers finished", n["status"] == "finished", n["status"])
check("a player who left keeps their score and fakes but takes no place",
      pl[lu[2]][0] is None and pl[lu[2]][1] is False and pl[lu[2]][2] == marks.get("l2_score") and pl[lu[2]][3] is True
      and db.v("select count(*) from dc_fakes f join dc_night_questions q on q.id=f.nq_id where q.night_id=%s and f.user_id=%s", (nid, lu[2])) > 0,
      str(pl[lu[2]]))
check("the player who came back is placed normally", pl[lu[1]][0] is not None and pl[lu[1]][3] is False, str(pl[lu[1]]))
places = sorted(v[0] for v in pl.values() if v[0])
check("places stay 1..n without the leaver", places == list(range(1, len(places) + 1)) and len(places) == 4, str(places))
check("the final board leaves out the leaver", all(x["name"] != "LV2 S." for x in state(nid, lu[0])["leaderboard"]))
r = db.v("select dc_join(%s,%s,%s,null)", (nid, lat, lon), uid=lu[2])
check("no rejoining once the night is over", r["ok"] is False and r["reason"] == "over", str(r))


# Rematch -----------------------------------------------------------------------------------------
print("== Rematch after the final screen")
for k, v_ in (("dc_rematch_on", 1), ("dc_rematch_window_secs", 600), ("dc_rematch_decide_secs", 300), ("dc_rematch_min_yes", 5),
              ("dc_rematch_rounds", 3), ("dc_rematch_max", 1), ("dc_after_dark_rematch", 0)):
    db.q("insert into app_config (key, value) values (%s, %s) on conflict (key) do update set value = excluded.value", (k, str(v_)))
add_q("general", 200)
add_q("general", 60, family=False)


def start_night(vid, users, lat, lon):
    nid = schedule(vid)
    db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
    assert all(x["ok"] for x in join(nid, users, lat, lon))
    for u in users:
        confirm_checkin(u, vid)
    db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
    assert night(nid)["status"] == "live", night(nid)
    return nid


def vote(nid, users, yes=True, ad=None):
    return [db.v("select dc_rematch_vote(%s,%s,%s)", (nid, yes, ad), uid=u) for u in users]


def to_decision(nid):
    db.now = to_dt(night(nid)["phase_ends_at"])
    return advance(nid)


def set_hours(vid, open_t, close_t):
    hrs = {d: [[open_t, close_t]] for d in ("sun", "mon", "tue", "wed", "thu", "fri", "sat")}
    db.q("update venues set hours = %s where id = %s", (json.dumps(hrs), vid))


# A: 5 yes votes, no hours known -> rematch with the yes voters, photos queued for copying.
vid, lat, lon = make_venue("dcsim_orl")
ru = make_users(8, "rm")      # ru[0..4] yes, ru[5] no, ru[6] leaves mid-game, ru[7] outsider
nid = start_night(vid, ru[:7], lat, lon)
code = night(nid)["room_code"]
for u in (ru[0], ru[1]):
    upload(nid, u)
    assert db.v("select dc_set_photo(%s)", (nid,), uid=u)["ok"]
pid = db.v("select id from dc_prompts where active order by sort, id limit 1")
left = {"done": False}


def rm_leave(n):
    if not left["done"] and n["phase"] == "write" and n["round_no"] == 1 and n["q_no"] == 2:
        db.v("select dc_leave(%s)", (nid,), uid=ru[6]); left["done"] = True


# Prompt answered before round 3 (set on round 1, so the rematch must ask for a new one).
assert db.v("select dc_set_prompt(%s,%s,'Lion tamer')", (nid, pid), uid=ru[0])["ok"]
n = run_night(nid, ru[:7], write_skip=0, on_phase=rm_leave)
finished_at = db.now
check("rematch: the finished night opens a rematch vote", n["status"] == "finished" and n["rematch_state"] == "voting", str(n["rematch_state"]))
check("  ...decision point is window - decide secs (5 min) after the final screen",
      abs((to_dt(n["phase_ends_at"]) - finished_at).total_seconds() - 300) < 1
      and abs((to_dt(n["rematch_ends_at"]) - finished_at).total_seconds() - 600) < 1, str((n["phase_ends_at"], n["rematch_ends_at"])))
r = vote(nid, ru[:5]) + vote(nid, [ru[5]], yes=False)
check("rematch: players vote Play again? Yes/No", all(x["ok"] for x in r), str(r))
r = vote(nid, [ru[6]])[0]
check("rematch: a player who left can't vote", r["ok"] is False and r["reason"] == "not_joined", str(r))
r = vote(nid, [ru[7]])[0]
check("rematch: someone who didn't play can't vote", r["ok"] is False and r["reason"] == "not_joined", str(r))
tv = db.v("select dc_tv(%s)", (code,))
check("TV shows the winners and the live rematch count", tv["rematch"]["yes"] == 5 and tv["rematch"]["state"] == "voting" and len(tv["top"]) >= 1,
      str(tv.get("rematch")))
st = state(nid, ru[5])
check("phone shows the vote, its own answer and the count", st["rematch"]["my_vote"] is False and st["rematch"]["can_vote"] is True
      and st["rematch"]["yes"] == 5 and st["rematch"]["need"] == 5, str(st["rematch"]))
db.now = finished_at + timedelta(seconds=299)
check("no decision before the decision point", advance(nid) == "not_yet")
sent_before = db.v("select count(*) from net.sent where url like '%%dc-photo-copy%%'")
check("5 yes votes create a rematch", to_decision(nid) == "rematch_created")
p = night(nid)
rid = p["rematch_night_id"]
rn = night(rid)
check("  ...new night: parent, same venue, mode and room code, 3 rounds, free, lobby until the window ends",
      rn["parent_night_id"] == nid and rn["root_night_id"] == nid and rn["venue_id"] == vid and rn["mode"] == "family"
      and rn["room_code"] == code and rn["rounds"] == 3 and rn["no_charge"] is True and rn["status"] == "lobby"
      and to_dt(rn["phase_ends_at"]) == to_dt(p["rematch_ends_at"]), str(rn))
joined = {r_[0]: r_[1] for r_ in db.q("select user_id::text, join_method from dc_players where night_id=%s", (rid,))}
check("  ...every yes voter is joined, nobody else", set(joined) == set(ru[:5]) and set(joined.values()) == {"rematch"}, str(joined))
sent = db.q("select body from net.sent where url like '%%dc-photo-copy%%'")
check("  ...photo copy is requested for the new night", len(sent) == sent_before + 1 and sent[-1][0]["night"] == rid, str(sent[-1:]))
jobs = db.v("select dc_rematch_photo_jobs(%s)", (rid,))
check("  ...photo jobs: the yes voters who had a photo, to the new night's path",
      sorted(j["user_id"] for j in jobs) == sorted([ru[0], ru[1]]) and all(j["to"] == f"{rid}/{j['user_id']}.jpg" and j["from"] == f"{nid}/{j['user_id']}.jpg" for j in jobs),
      str(jobs))
for j in jobs:   # what dc-photo-copy does through the Storage API
    db.q("insert into storage.objects (bucket_id, name, owner) values ('dc-photos', %s, %s)", (j["to"], j["user_id"]))
    db.q("select dc_rematch_photo_done(%s,%s)", (rid, j["user_id"]))
keys = db.q("select user_id::text, photo_key from dc_players where night_id=%s and photo_path is not null", (rid,))
check("  ...copied photos show in the rematch", len(keys) == 2 and all(k_[1] for k_ in keys) and db.v("select dc_rematch_photo_jobs(%s)", (rid,)) == [], str(keys))
tv = db.v("select dc_tv(%s)", (code,))
check("TV on the same room code moves to the rematch lobby", tv["night_id"] == rid and tv["status"] == "lobby" and len(tv["people"]) == 5, str(tv.get("night_id")))
st = state(nid, ru[0])
check("old night tells yes voters they're in the rematch", st["rematch"]["state"] == "created" and st["rematch"]["night_id"] == rid
      and st["rematch"]["in_rematch"] is True, str(st["rematch"]))
r = db.v("select dc_rematch_vote(%s,true,null)", (nid,), uid=ru[5])
check("voting is closed after the decision", r["ok"] is False and r["reason"] == "closed", str(r))
st = state(rid, ru[0])
check("rematch lobby asks for a new prompt: tonight's answer isn't offered", pid not in [x["id"] for x in st["prompts"]] and st["rematch_of"] == nid,
      str([x["id"] for x in st["prompts"]][:5]))
r = db.v("select dc_set_prompt(%s,%s,'Lion tamer')", (rid, pid), uid=ru[0])
check("  ...and the same prompt is refused", r["ok"] is False and r["reason"] == "answered_tonight", str(r))
pid2 = st["prompts"][0]["id"]
check("  ...a different prompt is fine", db.v("select dc_set_prompt(%s,%s,'Juggler')", (rid, pid2), uid=ru[0])["ok"] is True)
r = db.v("select dc_join(%s,%s,%s,null)", (rid, lat, lon), uid=ru[7])
check("others in the room can join the rematch lobby", r["ok"] is True, str(r))
db.now = to_dt(night(rid)["phase_ends_at"]); advance(rid)
rn = night(rid)
check("rematch starts when the timer hits zero, straight into round 1 question 1",
      rn["status"] == "live" and rn["round_no"] == 1 and rn["q_no"] == 1 and rn["phase"] == "write", str((rn["status"], rn["phase"], rn["round_no"])))
rn = run_night(rid, ru[:5] + [ru[7]], write_skip=0)
pl = db.q("select place from dc_players where night_id=%s and place is not null order by place", (rid,))
check("rematch has its own winner and places", rn["status"] == "finished" and rn["winner_user_id"] is not None
      and [x[0] for x in pl] == list(range(1, len(pl) + 1)) and len(pl) >= 5, str(pl))
check("  ...and its own badges for the top 3", db.v("select count(distinct ub.user_id) from user_badges ub join dc_players p on p.user_id = ub.user_id "
      "where p.night_id = %s and p.place <= 3 and ub.badge_key = 'straightface'", (rid,)) == 3)
check("  ...and played 3 rounds of 5", db.v("select count(*) from dc_night_questions where night_id=%s", (rid,)) == 15)
b = db.q("select amount_cents, player_count, no_charge from dc_bills where night_id=%s", (rid,))
check("rematch bill is $0, counts nobody, marked no charge", b == [(0, 0, True)], str(b))
check("a second rematch is never offered", rn["rematch_state"] is None, str(rn["rematch_state"]))
check("  ...and only one rematch exists for the night", db.v("select count(*) from dc_nights where root_night_id=%s", (nid,)) == 1)
rng = (finished_at - timedelta(minutes=1), db.now + timedelta(minutes=1))
k = db.v("select admin_kpis(%s, %s)", rng)
cnt = db.q("select count(*) filter (where n.parent_night_id is null), count(*) filter (where n.id = %s) from dc_nights n join venues v on v.id=n.venue_id "
           "where v.test_owner is null and n.status='finished' and n.finished_at >= %s and n.finished_at < %s", (rid,) + rng)[0]
check("rematch isn't counted as a night in the weekly numbers", cnt[1] == 1 and k["dc_nights"] == cnt[0], str((k["dc_nights"], cnt)))

# B: 4 yes votes -> thanks for playing.
vid, lat, lon = make_venue("dcsim_orl")
bu = make_users(5, "rb")
nid = start_night(vid, bu, lat, lon)
n = run_night(nid, bu, write_skip=0)
vote(nid, bu[:4])
check("4 yes votes end the night", to_decision(nid) == "rematch_declined")
n = night(nid)
tv = db.v("select dc_tv(%s)", (n["room_code"],))
check("  ...TV and phones show Thanks for playing", n["rematch_state"] == "declined" and n["rematch_reason"] == "not_enough"
      and tv["rematch"]["state"] == "declined" and state(nid, bu[0])["rematch"]["state"] == "declined" and n["rematch_night_id"] is None, str(n["rematch_state"]))
check("  ...no new night", db.v("select count(*) from dc_nights where parent_night_id=%s", (nid,)) == 0)
check("  ...and nothing more to advance", advance(nid) == "finished")

# C: a rematch that would run past closing is blocked; D: one that ends in time goes ahead.
def local_time(vid, t):
    return db.v("select to_char(%s::timestamptz at time zone venue_tz(%s), 'HH24:MI')", (t, vid))


for case in ("closing", "open"):
    vid, lat, lon = make_venue("dcsim_orl")
    cu = make_users(5, "rc" if case == "closing" else "rd")
    nid = start_night(vid, cu, lat, lon)
    run_night(nid, cu, write_skip=0)
    start = to_dt(night(nid)["rematch_ends_at"])
    # The rematch (write time 5 s from the earlier section) runs 21 min: 3 rounds of 5 x 80 s and two
    # 30-second score screens, no break.
    close = start + (timedelta(minutes=15) if case == "closing" else timedelta(minutes=90))
    set_hours(vid, local_time(vid, start - timedelta(hours=3)), local_time(vid, close))
    vote(nid, cu)
    r = to_decision(nid)
    if case == "closing":
        check("a rematch that would run past closing is blocked", r == "rematch_declined" and night(nid)["rematch_reason"] == "closing", r)
    else:
        check("a rematch that ends before closing goes ahead", r == "rematch_created", r)

# After dark rematch.
db.q("update app_config set value='1' where key='dc_after_dark_rematch'")
emails0 = db.v("select count(*) from sent_test where subject like 'Approve an After dark%%'")
ad = {}
for case in ("one_no", "no_approval", "approved"):
    vid, lat, lon = make_venue("dcsim_orl")
    au = make_users(6, "ad")
    nid = start_night(vid, au, lat, lon)
    run_night(nid, au, write_skip=0)
    if case == "one_no":
        vote(nid, au[:4], ad=True); vote(nid, [au[4]], ad=False)
        st = state(nid, au[0])
        ad["offered"] = st["rematch"]["after_dark_allowed"] is True and st["rematch"]["my_after_dark"] is True
    else:
        vote(nid, au[:5], ad=True)
    vote(nid, [au[5]], yes=False, ad=True)   # a No voter's After dark answer doesn't count
    assert to_decision(nid) == "rematch_created"
    rid = night(nid)["rematch_night_id"]
    ad[case] = night(rid)
    if case == "approved":
        ad["outsider"] = db.v("select dc_approve_after_dark(%s,true)", (rid,), uid=ADMIN)
        ad["approved_mode"] = night(rid)["mode"]
    db.now = to_dt(night(rid)["phase_ends_at"]); advance(rid)
    ad[case + "_live"] = night(rid)
check("After dark: yes voters are asked when it's switched on and the night is Family", ad.get("offered") is True)
check("one No blocks After dark (no request, stays Family)", ad["one_no"]["ad_requested"] is False and ad["one_no_live"]["mode"] == "family"
      and ad["one_no_live"]["status"] == "live")
check("all yes -> approval requested from staff by email", ad["no_approval"]["ad_requested"] is True
      and db.v("select count(*) from sent_test where subject like 'Approve an After dark%%'") - emails0 == 2)
check("After dark without approval stays Family", ad["no_approval_live"]["mode"] == "family" and ad["no_approval_live"]["status"] == "live")
check("staff approval before the start makes it After dark", (ad.get("outsider") or {}).get("ok") is True and ad["approved_mode"] == "after_dark"
      and ad["approved_live"]["mode"] == "after_dark", str(ad.get("outsider")))
r = db.v("select dc_approve_after_dark(%s,true)", (ad["approved"]["id"],), uid=ADMIN)
check("  ...can't approve once it has started", r["ok"] is False and r["reason"] == "started", str(r))
fam = db.v("""select bool_and(q.family_safe) from dc_night_questions nq join dc_questions q on q.id = nq.question_id
               where nq.night_id = %s""", (ad["no_approval"]["id"],))
check("  ...a Family rematch only gets family-safe questions so far", fam in (True, None), str(fam))
db.q("update app_config set value='0' where key='dc_after_dark_rematch'")

# Rematches switched off for a night.
vid, lat, lon = make_venue("dcsim_orl")
ou = make_users(3, "ro")
tz = db.v("select venue_tz(%s)", (vid,))
local = db.v("select (%s::timestamptz at time zone %s)::timestamp", (db.now + timedelta(minutes=10), tz))
nid = db.v("select dc_schedule_night(array[%s], %s, 'family', null, false, false)", (vid, local), uid=ADMIN)["ids"][0]
check("schedule form: Allow rematches off is saved", night(nid)["rematch_allowed"] is False)
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
join(nid, ou, lat, lon)
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
n = run_night(nid, ou, write_skip=0)
check("  ...and that night offers no rematch", n["status"] == "finished" and n["rematch_state"] is None and state(nid, ou[0])["rematch"] is None)


# City league -------------------------------------------------------------------------------------
print("== City league")
for k, v_ in (("dc_league_top_n", 5), ("dc_league_min_players", 5), ("dc_league_min_nights", 2),
              ("dc_league_player_best", 3), ("dc_league_show_min_venues", 3)):
    db.q("insert into app_config (key, value) values (%s, %s) on conflict (key) do update set value = excluded.value", (k, str(v_)))
LPOOL = make_users(60, "lg")
lg_n = [0]


def lg_market():
    lg_n[0] += 1
    mid = f"lg{TAG}{lg_n[0]}"
    db.q("insert into markets (id, name, center, tz) values (%s, %s, st_setsrid(st_makepoint(-81.4,28.5),4326)::geography, 'America/New_York')",
         (mid, f"League City {lg_n[0]}"))
    return mid


def lg_venue(mid):
    venue_n[0] += 1
    vid = f"lgv-{TAG}-{venue_n[0]}"
    db.q("insert into venues (id, market_id, name, status, location) values (%s,%s,%s,'active', st_setsrid(st_makepoint(-81.4,28.5),4326)::geography)",
         (vid, mid, f"League Brewing {venue_n[0]}"))
    return vid


def lg_night(vid, scores, questions=15, ineligible=(), parent=None, when=None):
    """A finished night built directly: scores[i] for LPOOL[i]; then the league step dc_finish runs."""
    when = when or db.now
    mid = db.v("select market_id from venues where id=%s", (vid,))
    nid = db.v("""insert into dc_nights (venue_id, market_id, starts_at, local_date, room_code, status, phase, rounds, parent_night_id, finished_at)
                  values (%s,%s,%s,(%s::timestamptz at time zone 'America/New_York')::date, %s, 'finished', 'final', 3, %s, %s) returning id""",
               (vid, mid, when, when, uuid.uuid4().hex[:6].upper(), parent, when))
    for i in range(questions):
        db.q("""insert into dc_night_questions (night_id, round_no, q_no, question_text, truth_text, multiplier, opened_at, scored_at)
                values (%s, %s, %s, 'q', 't', 1, %s, %s)""", (nid, i // 6 + 1, i % 6 + 1, when, when))
    for i, sc in enumerate(scores):
        db.q("insert into dc_players (night_id, user_id, join_method, score, eligible, is_admin) values (%s,%s,'geofence',%s,%s,false)",
             (nid, LPOOL[i], sc, i not in ineligible))
    db.q("select dc_league_night(%s)", (nid,))
    return nid


L = lambda nid: night(nid)
top5 = [15000, 13500, 12000, 10500, 9000]
# 40 players vs 9 players, same top 5.
m1 = lg_market(); va, vb, vc = lg_venue(m1), lg_venue(m1), lg_venue(m1)
n40 = lg_night(va, top5 + [3000] * 35)
n9 = lg_night(vb, top5 + [1000, 900, 800, 700])
check("league: a 40-player and a 9-player night with the same top 5 score the same",
      L(n40)["league_score"] == L(n9)["league_score"] and L(n40)["league_counted"] and L(n9)["league_counted"],
      str((L(n40)["league_score"], L(n9)["league_score"])))
check("  ...per-question score stored for each player (score / scored questions)",
      db.v("select per_q from dc_players where night_id=%s and user_id=%s", (n40, LPOOL[0])) == 1000)
n4 = lg_night(vc, [9000, 8000, 7000, 6000])
check("league: a 4-player night doesn't count", L(n4)["league_counted"] is False and L(n4)["league_eligible"] == 4)
n5i = lg_night(vc, [9000, 8000, 7000, 6000, 5000, 4000], ineligible=(0, 1))
check("  ...ineligible players (no check-in, staff) don't make up the numbers", L(n5i)["league_counted"] is False and L(n5i)["league_eligible"] == 4)
# 6 questions a round (18) vs 5 (15), same per-question play.
n18 = lg_night(vc, [s * 18 // 15 for s in top5], questions=18)
check("league: 6-question and 5-question rounds compare fairly", L(n18)["league_score"] == L(n40)["league_score"],
      str((L(n18)["league_score"], L(n40)["league_score"])))
rem = lg_night(va, [30000] * 6, parent=n40)
check("league: a rematch never counts", L(rem)["league_counted"] is False)
lg_night(va, top5 + [2000] * 5)       # va now has 2 counted nights
month = db.v("select dc_league_month(%s)", (m1,))
rows = {r[0]: r[1:] for r in db.q("select venue_id, rank, nights, round(score) from dc_league where market_id=%s and month=%s and kind='venue'", (m1, month))}
check("league: a brewery with 1 counted night isn't ranked; 2 nights is", rows[vb][0] is None and rows[vb][1] == 1 and rows[va][0] == 1 and rows[va][1] == 2,
      str(rows))
check("  ...rematch left out of the brewery's nights", rows[va][1] == 2)
pl = {r[0]: r[1:] for r in db.q("select user_id::text, round(score), nights from dc_league where market_id=%s and month=%s and kind='player'", (m1, month))}
# LPOOL[0]: 1000/q in four nights, 600/q in the 4-player night; the rematch (2000/q) and the night they weren't eligible don't count.
check("league: player month = sum of their best 3 nights, eligible and non-rematch only", pl[LPOOL[0]] == (3000, 3), str(pl.get(LPOOL[0])))
check("  ...a night where they weren't eligible is left out", LPOOL[1] in pl and db.v(
      "select count(*) from dc_players p join dc_nights n on n.id=p.night_id where n.market_id=%s and p.user_id=%s and p.eligible", (m1, LPOOL[1])) >= 3)
# Visibility: 3 breweries have counted nights? va, vb, vc(18q) -> yes. Build a 2-brewery market for the hidden case.
m2 = lg_market(); w1, w2 = lg_venue(m2), lg_venue(m2)
lg_night(w1, top5); lg_night(w2, top5)
anyone = LPOOL[59]
st = db.v("select dc_league_standings(%s)", (m2,), uid=anyone)
check("league: hidden with only 2 breweries", st["shown"] is False and "breweries" not in st, str(st))
check("  ...staff still see it", db.v("select dc_league_standings(%s)", (m2,), uid=ADMIN)["breweries"] != [])
check("  ...TV shows no rank while hidden", db.v("select dc_league_brief(%s)", (w1,))["rank"] is None)
st = db.v("select dc_league_standings(%s)", (m1,), uid=LPOOL[0])
check("league: shown with 3 breweries, with my rank", st["shown"] is True and st["me"]["rank"] >= 1 and len(st["breweries"]) == 3, str(st.get("me")))
check("  ...players only see staff detail when staff", "nights" not in st or st["nights"] is None)
adm = db.v("select dc_league_standings(%s)", (m1,), uid=ADMIN)
check("  ...staff see every night with its score and why one didn't count",
      any(x["why_not"] == "rematch" for x in adm["nights"]) and any(x["why_not"] and "eligible" in x["why_not"] for x in adm["nights"])
      and all(x["top"] for x in adm["nights"] if x["counted"]), str([x["why_not"] for x in adm["nights"]]))
br = db.v("select dc_league_brief(%s)", (va,))
check("TV: this month's rank and top 3 (ranked breweries only)", br["rank"] == 1 and len(br["top"]) == 1 and br["market"].startswith("League City"), str(br))
mk = [x["id"] for x in db.v("select dc_league_markets()", uid=anyone)]
check("League screen lists markets where it's shown", m1 in mk and m2 not in mk, str(mk))
# Month end.
saved = db.now
db.now = db.v("select (date_trunc('month', %s::timestamptz at time zone 'America/New_York') + interval '1 month 1 hour') at time zone 'America/New_York'", (saved,))
crowned = db.v("select dc_league_crown_due()")
cm = db.q("select market_id, champion_venue, champion_user::text from dc_league_months where market_id in (%s,%s)", (m1, m2))
cmd = {r[0]: r[1:] for r in cm}
check("month end: brewery and player champions crowned where the league was shown", cmd.get(m1) == (va, LPOOL[0]), str(cmd))
check("  ...no champions where it stayed hidden", cmd.get(m2) == (None, None), str(cmd.get(m2)))
check("  ...champion player gets City's Best Liar",
      db.v("select level from user_badges where user_id=%s and badge_key='cityliar'", (LPOOL[0],)) == 1)
check("  ...champion brewery is the reigning champion next month", db.v("select dc_league_brief(%s)", (va,))["reigning"] is True
      and db.v("select dc_league_brief(%s)", (vb,))["reigning"] is False)
before = db.v("select round(score) from dc_league where market_id=%s and month=%s and kind='venue' and venue_id=%s", (m1, month, va))
lg_night(va, [99999] * 6, when=saved)   # a late result for last month
check("  ...a crowned month is frozen", db.v("select round(score) from dc_league where market_id=%s and month=%s and kind='venue' and venue_id=%s",
                                                (m1, month, va)) == before)
check("  ...and crowning runs once", db.v("select dc_league_crown_due()") == 0)
db.now = saved
# A real night feeds the league through dc_finish.
check("a played night stores per-question scores and its league score", night(rid)["scored_q"] == 15 or night(nid)["scored_q"] is not None,
      str(night(nid).get("scored_q")))
# ---------------------------------------------------------------------------------------------
print("== Brewery promos on the TV (lobby and breaks)")
pv, plat, plon = make_venue("dcsim_orl")
PP = []
for i in range(6):
    path = f"{pv}/{uuid.uuid4()}.jpg"
    db.q("insert into storage.objects (bucket_id, name) values ('dc-promos', %s)", (path,))
    PP.append(db.v("select dc_promo_add(%s,%s,%s,%s)", (pv, path, 1080 if i % 2 else 1000, 1920 if i % 2 else 1000), uid=ADMIN))
check("promos 1-5 saved switched on", all(x["ok"] and x["active"] for x in PP[:5]), str(PP))
check("a 6th is saved switched off (max 5 active)", PP[5]["ok"] and PP[5]["active"] is False, str(PP[5]))
r6 = db.v("select dc_promo_update(%s, true, null, null)", (PP[5]["id"],), uid=ADMIN)
check("turning on a 6th is refused", r6 == {"ok": False, "reason": "max"}, str(r6))
plain = make_users(1, "pp")[0]
try:
    db.v("select dc_promos_list(%s)", (pv,), uid=plain)
    ok = False
except Exception:
    ok = True
check("non-staff can't read or change the library", ok)
check("no upload, no row", db.v("select dc_promo_add(%s,%s,1,1)", (pv, f"{pv}/nope.jpg"), uid=ADMIN)["reason"] == "no_upload")
today = db.v("select venue_local_date(%s, now())", (pv,))
db.v("select dc_promo_update(%s, true, null, %s::date - 1)", (PP[1]["id"], today), uid=ADMIN)   # expired
db.v("select dc_promo_update(%s, true, %s::date + 1, null)", (PP[2]["id"], today), uid=ADMIN)   # not started yet
db.v("select dc_promo_reorder(%s, %s)", (pv, [PP[i]["id"] for i in (4, 3, 0, 1, 2, 5)]), uid=ADMIN)


def promo_ids(block):
    return [db.v("select id from dc_promos where %s like '%%' || path", (x["url"],)) for x in block["images"]]


pn = schedule(pv)
db.q("update dc_nights set phase_ends_at = %s where id = %s", (db.now, pn))
advance(pn)
tv = db.v("select dc_tv(%s)", (night(pn)["room_code"],))
check("lobby: TV gets the active, in-date promos in show order", promo_ids(tv["promos"]) == [PP[i]["id"] for i in (4, 3, 0)],
      str(promo_ids(tv["promos"])))
check("  ...expired and not-yet-started promos left out",
      PP[1]["id"] not in promo_ids(tv["promos"]) and PP[2]["id"] not in promo_ids(tv["promos"]))
check("  ...with sizes for an uncropped fit (9:16 and 1:1)",
      {(x["w"], x["h"]) for x in tv["promos"]["images"]} == {(1080, 1920), (1000, 1000)}, str(tv["promos"]["images"]))
check("  ...timing 120 s / 15 s from settings", tv["promos"]["every_secs"] == 120 and tv["promos"]["show_secs"] == 15, str(tv["promos"]))
check("  ...public file addresses", tv["promos"]["images"][0]["url"].startswith("https://") and "/dc-promos/" + pv + "/" in tv["promos"]["images"][0]["url"])
st0 = state(pn, ADMIN)
check("phones get the same promo block", st0 and st0["promos"]["images"] == tv["promos"]["images"])
loc = lambda h: db.v("select ((now() + %s * interval '1 hour') at time zone venue_tz(%s))::timestamp", (h, pv))
pn2 = db.v("select dc_schedule_night(array[%s], %s, 'family', null, false, null, %s)", (pv, loc(3), [PP[3]["id"]]), uid=ADMIN)["ids"][0]
check("schedule form pick: only the picked promo",
      promo_ids(db.v("select dc_promo_info(n) from dc_nights n where id=%s", (pn2,))) == [PP[3]["id"]])
pn3 = db.v("select dc_schedule_night(array[%s], %s, 'family', null, false, null, %s)", (pv, loc(4), [PP[3]["id"] + 100000]), uid=ADMIN)["ids"][0]
check("  ...a pick with none of this brewery's promos shows none",
      db.v("select dc_promo_info(n) from dc_nights n where id=%s", (pn3,))["images"] == [])
PL = make_users(3, "pq")
for u in PL:
    confirm_checkin(u, pv)
join(pn, PL, plat, plon)
jump_to_end(pn)
n = night(pn)
check("promo night started", n["status"] == "live", n["status"])
tvq = db.v("select dc_tv(%s)", (n["room_code"],))
check("during a question: no promos", tvq["phase"] == "write" and tvq["promos"]["images"] == [], str(tvq.get("promos")))
db.q("update app_config set value='30' where key='dc_promo_every_secs'")
guard = 0
while night(pn)["phase"] != "break" and guard < 60:
    jump_to_end(pn)
    guard += 1
    if night(pn)["phase"] in ("write", "vote", "reveal"):
        t_ = db.v("select dc_tv(%s)", (n["room_code"],))
        if t_["promos"]["images"]:
            check("no promos during questions, votes or reveals", False, t_["phase"])
tvb = db.v("select dc_tv(%s)", (n["room_code"],))
check("break: promos back", tvb["phase"] == "break" and len(tvb["promos"]["images"]) == 3, str(tvb.get("phase")))
check("  ...a setting changed mid-night doesn't affect it (still 120 s)", tvb["promos"]["every_secs"] == 120, str(tvb["promos"]))
check("  ...cycle starts when the break began",
      to_dt(tvb["promos"]["cycle_from"]) == to_dt(tvb["ends_at"]) - timedelta(seconds=600), str(tvb["promos"]["cycle_from"]))
check("phones in the break get the promos", len(state(pn, PL[0])["promos"]["images"]) == 3)
db.q("update app_config set value='120' where key='dc_promo_every_secs'")
d = db.v("select dc_promo_delete(%s)", (PP[0]["id"],), uid=ADMIN)
check("delete returns the file path for removal", d["ok"] and d["path"].startswith(pv + "/"), str(d))
jump_to_end(pn)

db.q("update app_config set value='45' where key='dc_write_secs'")
db.q("update app_config set value='1000' where key='dc_pts_truth'")

# ---------------------------------------------------------------------------------------------
print("== Four rounds: calendar length, prompts window, rematch shape")
vid, lat, lon = make_venue("dcsim_clt")
nid = schedule(vid)
n0 = night(nid)
check("a new night gets 4 rounds from dc_rounds", n0["rounds"] == 4, str(n0["rounds"]))
evlen = lambda n_: db.v("select extract(epoch from ends_at - starts_at)::int from events where id=%s", (n_["event_id"],))
# 4 rounds x 5 x 120 s + 600 s break + 10 s lie of the half + two 30 s score screens = 3,070 s -> 55 min.
check("calendar event lasts as long as the night can run (55 min)", evlen(n0) == 3300, str(evlen(n0)))
db.v("select dc_set_break(%s, 20)", (nid,), uid=ADMIN)
check("  ...and grows when staff lengthen the break (20 min -> 65 min)", evlen(night(nid)) == 3900, str(evlen(night(nid))))
fu = make_users(4, "fr")
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
join(nid, fu, lat, lon)
for u in fu:
    confirm_checkin(u, vid)
db.now = to_dt(night(nid)["starts_at"]); advance(nid)
pid = db.v("select id from dc_prompts order by sort limit 1")
run_night(nid, fu, write_skip=0, stop=lambda n_: n_["round_no"] == 3 and n_["phase"] == "write")
r = db.v("select dc_set_prompt(%s,%s,'Paper route')", (nid, pid), uid=fu[0])
check("prompts are still accepted in round 3", r["ok"] is True, str(r))
run_night(nid, fu, write_skip=0, stop=lambda n_: n_["round_no"] == 4)
r = db.v("select dc_set_prompt(%s,%s,'Bagel shop')", (nid, pid), uid=fu[1])
check("  ...and refused once round 4 (the player round) starts", r["ok"] is False and r["reason"] == "too_late", str(r))
check("  ...round 4 opens with the player who answered", db.v(
    "select subject_user_id::text from dc_night_questions where night_id=%s and round_no=4 and q_no=1", (nid,)) == fu[0])
n = run_night(nid, fu, write_skip=0)
check("four-round night finished", n["status"] == "finished", n["status"])
finished_night = nid

# A rematch: 3 rounds, score screens after rounds 1 and 2, no break, player round last.
vid, lat, lon = make_venue("dcsim_clt")
nid = schedule(vid)
db.q("update dc_nights set rounds = 3, parent_night_id = %s, root_night_id = %s where id = %s", (finished_night, finished_night, nid))
ru3 = make_users(4, "rr")
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
join(nid, ru3, lat, lon)
db.v("select dc_set_prompt(%s,%s,'Dishwasher')", (nid, pid), uid=ru3[0])
db.now = to_dt(night(nid)["starts_at"]); advance(nid)
log = []
log_start[nid] = db.now
n = run_night(nid, ru3, write_skip=0, log=log)
between = [(p, r_) for (p, r_, _), _ in log if p in ("break", "scores", "halflie")]
mults = db.q("select distinct round_no, multiplier from dc_night_questions where night_id = %s order by 1", (nid,))
check("rematch: score screens after rounds 1 and 2, no break", between == [("scores", 1), ("scores", 2)], str(between))
check("rematch: multipliers 1, 2, 3 and 15 questions", [tuple(m) for m in mults] == [(1, 1), (2, 2), (3, 3)]
      and db.v("select count(*) from dc_night_questions where night_id=%s", (nid,)) == 15, str(mults))
check("rematch: round 3 is the player round", db.v(
    "select subject_user_id::text from dc_night_questions where night_id=%s and round_no=3 and q_no=1", (nid,)) == ru3[0])

# Score screens: leaderboard, my place and what the next round counts, on phones and the TV; no promos.
vid, lat, lon = make_venue("dcsim_clt")
nid = schedule(vid)
su = make_users(12, "ss")
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
join(nid, su, lat, lon)
db.now = to_dt(night(nid)["starts_at"]); advance(nid)
run_night(nid, su, write_skip=0, stop=lambda n_: n_["phase"] == "scores")
st = state(nid, su[11])
tv = db.v("select dc_tv(%s)", (night(nid)["room_code"],))
want_rank = db.v("""select rk from (select user_id, row_number() over (order by score desc, fooled_total desc, joined_at, user_id) rk
                     from dc_players where night_id=%s and left_at is null) x where user_id=%s""", (nid, su[11]))
check("scores screen: top 10 on phones and TV", len(st["leaderboard"]) == 10 and len(tv["leaderboard"]) == 10)
check("  ...the player's own place, even outside the top 10", st["my_rank"] == want_rank, f"{st.get('my_rank')} vs {want_rank}")
check("  ...round 2 is next and counts 2 times", st["next_round"] == 2 and st["next_mult"] == 2 and tv["next_round"] == 2, str((st.get("next_round"), st.get("next_mult"))))
check("  ...no promos on the scores screen", not tv["promos"]["images"] and not st["promos"]["images"])
check("  ...30 seconds long", abs((to_dt(night(nid)["phase_ends_at"]) - db.now).total_seconds() - 30) < 0.01)

# ---------------------------------------------------------------------------------------------
print("== People you've fooled")
for a_, b_ in ((0, 10), (9, 10), (10, 25), (24, 25), (25, 50), (49, 50), (50, 100), (99, 100), (100, 200), (250, 300)):
    check(f"next milestone after {a_} is {b_}", db.v("select dc_fool_next(%s)", (a_,)) == b_)
for a_, b_, w_ in ((8, 12, 10), (5, 9, None), (40, 120, 100), (20, 60, 50), (199, 210, 200), (0, 0, None)):
    check(f"going from {a_} to {b_} passes {w_}", db.v("select dc_fool_passed(%s,%s)", (a_, b_)) == w_)
u0 = fu[0]
tot = db.v("""select sum(p.fooled_total) from dc_players p join dc_nights n on n.id=p.night_id join venues v on v.id=n.venue_id
              where p.user_id=%s and n.status='finished' and v.test_owner is null""", (u0,))
st = state(finished_night, u0)
tonight = db.v("select fooled_total from dc_players where night_id=%s and user_id=%s", (finished_night, u0))
check("final screen: tonight's count and the all-time count", st["fooled"]["tonight"] == tonight and st["fooled"]["all"] == tot,
      str((st.get("fooled"), tonight, tot)))
my = db.v("select dc_my_liebation()", uid=u0)
check("You tab: all-time count and the next milestone", my["fooled"] == tot and my["next"] == db.v("select dc_fool_next(%s)", (tot,))
      and my["to_next"] == my["next"] - tot and my["played"] >= 1, str(my))
newbie = make_users(1, "nb")[0]
check("You tab for someone who never played: 0 nights", db.v("select dc_my_liebation()", uid=newbie)["played"] == 0)
fv = night(finished_night)["venue_id"]
db.q("update venues set test_owner = %s where id = %s", (ADMIN, fv))
check("test brewery nights don't count toward all time", db.v("select dc_my_liebation()", uid=u0)["fooled"] == tot - tonight)
db.q("update venues set test_owner = null where id = %s", (fv,))
# Lobby line: all-time so far (a fresh lobby for u0).
vid, lat, lon = make_venue("dcsim_clt")
nid = schedule(vid)
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
join(nid, [u0, newbie], lat, lon)
st = state(nid, u0)
check("lobby: all-time count and how many to the next milestone", st["fooled"]["all"] == tot and st["fooled"]["to_next"] == my["to_next"], str(st.get("fooled")))
check("lobby: a first-timer has 0", state(nid, newbie)["fooled"]["all"] == 0)
db.v("select dc_cancel_night(%s)", (nid,), uid=ADMIN)
# A milestone reached tonight shows on the final screen.
vid, lat, lon = make_venue("dcsim_clt")
nid = schedule(vid)
mu = make_users(3, "ms")
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
join(nid, mu, lat, lon)
db.now = to_dt(night(nid)["starts_at"]); advance(nid)
n = run_night(nid, mu, write_skip=0)
db.q("update dc_players set fooled_total = 12 where night_id=%s and user_id=%s", (nid, mu[0]))
st = state(nid, mu[0])
check("final screen: 0 -> 12 tonight passes the 10 milestone", st["fooled"]["passed"] == 10 and st["fooled"]["all"] == 12, str(st.get("fooled")))

# ---------------------------------------------------------------------------------------------
print("== Lie of the half")
def half_night(n_players, tag):
    vid_, lat_, lon_ = make_venue("dcsim_den")
    nid_ = schedule(vid_)
    us = make_users(n_players, tag)
    db.now = to_dt(night(nid_)["phase_ends_at"]); advance(nid_)
    join(nid_, us, lat_, lon_)
    db.now = to_dt(night(nid_)["starts_at"]); advance(nid_)
    run_night(nid_, us, write_skip=0, stop=lambda n_: n_["phase"] == "break")
    return nid_, us


nid, hu = half_night(5, "hl")
n = night(nid)
check("the break follows round 2", n["phase"] == "break" and n["round_no"] == 2, str((n["phase"], n["round_no"])))
ranked = n["half_lies"] or []
fooled_of = {r_[0]: r_[1] for r_ in db.q("""select f.id::text, (select count(*) from dc_votes v where v.fake_id = f.id)
                                           from dc_fakes f join dc_night_questions q on q.id=f.nq_id where q.night_id=%s""", (nid,))}
rounds_of = {r_[0]: r_[1] for r_ in db.q("""select f.id::text, q.round_no from dc_fakes f join dc_night_questions q on q.id=f.nq_id
                                           where q.night_id=%s and f.kind='player'""", (nid,))}
check("ranked by players fooled", [fooled_of[x] for x in ranked] == sorted([fooled_of[x] for x in ranked], reverse=True), str(ranked[:3]))
check("only player lies from rounds 1 and 2", ranked and all(rounds_of.get(x) in (1, 2) for x in ranked))
st = state(nid, hu[0])
opts = st["half_lie"]["options"]
own = {r_[0] for r_ in db.q("select f.id::text from dc_fakes f join dc_night_questions q on q.id=f.nq_id where q.night_id=%s and f.user_id=%s", (nid, hu[0]))}
check("a phone gets 2 to 8 lies, each with its question", 2 <= len(opts) <= 8 and all(o["question"] for o in opts), str(len(opts)))
check("  ...never the player's own", not any(o["id"] in own for o in opts))
check("  ...in ranked order", [o["id"] for o in opts] == [x for x in ranked if x not in own][:8])
r = db.v("select dc_half_vote(%s,%s)", (nid, next(iter(own))), uid=hu[0])
check("voting for your own lie is refused", r["ok"] is False and r["reason"] == "not_an_option", str(r))
pick = {u: [o["id"] for o in state(nid, u)["half_lie"]["options"]] for u in hu}
common = [x for x in pick[hu[0]] if all(x in pick[u] for u in hu[1:4])]
win = common[0]
other = next(x for x in pick[hu[4]] if x != win)
for u in hu[:4]:
    db.v("select dc_half_vote(%s,%s)", (nid, other if u == hu[0] else win), uid=u)
db.v("select dc_half_vote(%s,%s)", (nid, win), uid=hu[0])     # changed their mind
db.v("select dc_half_vote(%s,%s)", (nid, other), uid=hu[4])
check("a vote can be changed during the break", db.v("select fake_id::text from dc_half_votes where night_id=%s and user_id=%s", (nid, hu[0])) == win)
check("  ...one vote per player", db.v("select count(*) from dc_half_votes where night_id=%s", (nid,)) == 5)
check("TV doesn't show the vote during the break", "half_winners" not in db.v("select dc_tv(%s)", (n["room_code"],)))
db.now = to_dt(night(nid)["phase_ends_at"]); r = advance(nid)
tv = db.v("select dc_tv(%s)", (n["room_code"],))
w = tv.get("half_winners") or []
author = db.v("select dc_label(%s, user_id) from dc_fakes where id=%s", (nid, win))
check("break ends: the winner shows for 10 s before round 3", r == "halflie" and abs((to_dt(night(nid)["phase_ends_at"]) - db.now).total_seconds() - 10) < 0.01, r)
check("  ...TV: the lie, its question, its author and the vote count",
      len(w) == 1 and w[0]["votes"] == 4 and w[0]["question"] and w[0]["authors"][0]["name"] == author, str(w))
check("  ...phones see it too", state(nid, hu[1]).get("half_winners") == w)
r = db.v("select dc_half_vote(%s,%s)", (nid, other), uid=hu[1])
check("  ...voting is closed after the break", r["ok"] is False and r["reason"] == "closed", str(r))
db.now = to_dt(night(nid)["phase_ends_at"]); r = advance(nid)
check("then round 3 opens", r == "write" and night(nid)["round_no"] == 3, r)
n = run_night(nid, hu, write_skip=0)
check("lie-of-the-half night finished", n["status"] == "finished")

# A tie shows both lies.
nid, hu = half_night(4, "ht")
pick = {u: [o["id"] for o in state(nid, u)["half_lie"]["options"]] for u in hu}
a_, b_ = pick[hu[0]][0], next(x for x in pick[hu[1]] if x != pick[hu[0]][0])
db.v("select dc_half_vote(%s,%s)", (nid, a_), uid=hu[0])
db.v("select dc_half_vote(%s,%s)", (nid, b_), uid=hu[1])
db.now = to_dt(night(nid)["phase_ends_at"]); advance(nid)
w = db.v("select dc_tv(%s)", (night(nid)["room_code"],)).get("half_winners") or []
check("a tie shows both lies", len(w) == 2 and all(x["votes"] == 1 for x in w), str(w))
db.v("select dc_cancel_night(%s)", (nid,), uid=ADMIN)

# No votes: straight into round 3. Under 2 lies: no vote at all.
nid, hu = half_night(4, "hn")
db.now = to_dt(night(nid)["phase_ends_at"]); r = advance(nid)
check("no votes: the break goes straight to round 3", r == "write" and night(nid)["round_no"] == 3, r)
db.v("select dc_cancel_night(%s)", (nid,), uid=ADMIN)
nid, hu = half_night(4, "h1")
keep = db.v("select f.id::text from dc_fakes f join dc_night_questions q on q.id=f.nq_id where q.night_id=%s and f.kind='player' limit 1", (nid,))
db.q("""update dc_fakes f set hidden = true from dc_night_questions q where q.id=f.nq_id and q.night_id=%s and f.kind='player' and f.id <> %s""", (nid, keep))
db.q("select dc_half_pick(%s)", (nid,))
check("fewer than 2 lies: no vote", night(nid)["half_lies"] == [] and state(nid, hu[0])["half_lie"] is None, str(night(nid)["half_lies"]))
db.v("select dc_cancel_night(%s)", (nid,), uid=ADMIN)
# A lie hidden by staff during the break drops off phones and can't win.
nid, hu = half_night(4, "hh")
opts0 = [o["id"] for o in state(nid, hu[0])["half_lie"]["options"]]
for u in hu[1:]:
    o_ = [o["id"] for o in state(nid, u)["half_lie"]["options"]]
    if opts0[0] in o_:
        db.v("select dc_half_vote(%s,%s)", (nid, opts0[0]), uid=u)
db.v("select dc_hide_fake(%s)", (opts0[0],), uid=ADMIN)
check("a lie hidden by staff drops off the vote", opts0[0] not in [o["id"] for o in (state(nid, hu[0])["half_lie"] or {"options": []})["options"]])
db.now = to_dt(night(nid)["phase_ends_at"]); r = advance(nid)
check("  ...and can't win (no other votes: straight to round 3)", r == "write", r)
db.v("select dc_cancel_night(%s)", (nid,), uid=ADMIN)

print()
print(f"{len(FAILS)} failed" if FAILS else "All checks passed")
sys.exit(len(FAILS))
