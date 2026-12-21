#!/usr/bin/env python3
"""Liebation load test (Aubrey, Dec 21): 20 venues in 2 time zones, all starting the same minute,
40 players each, against a scratch database. Never run it against the live project: it creates
fake users, breweries and nights.

    python3 supabase/tests/dc_load_test.py "dbname=dc host=/var/run/postgresql"

It reuses the helpers at the top of dont_crack_sim.py (scratch markets, fake users, the dc.now
test clock). It checks the advancer flag, the TV topic and the 5-second backstop, then times the
database calls a full room makes at the busiest moments: everyone joining, the lobby ending,
everyone writing a fake, and a phase ending in all 20 nights at once. Realtime itself isn't
running here, so message rates are counted from what the database sends (realtime.messages)
times the screens listening on each topic.
"""
import os
import statistics
import sys
import threading
import time
from datetime import timedelta

SIM = os.path.join(os.path.dirname(os.path.abspath(__file__)), "dont_crack_sim.py")
src = open(SIM).read()
exec(compile(src[:src.index("\ndef expected_len")], SIM, "exec"))  # noqa: S102 - our own test helpers

VENUES, PLAYERS, ADVANCERS = 20, 40, 3
THREADS = int(os.environ.get("LOAD_THREADS", "40"))
timings = {}


def timed(label, fn):
    t0 = time.perf_counter()
    try:
        return fn()
    finally:
        timings.setdefault(label, []).append((time.perf_counter() - t0) * 1000)


def burst(label, calls):
    """Run calls [(sql, args, uid)] at once from THREADS connections; returns (results, wall ms, errors)."""
    out, errs, lock = [None] * len(calls), [], threading.Lock()
    idx = iter(range(len(calls)))
    gate = threading.Barrier(THREADS)

    def worker():
        d = DB()
        d.now = db.now
        gate.wait()
        while True:
            with lock:
                i = next(idx, None)
            if i is None:
                return
            sql, args, uid = calls[i]
            try:
                out[i] = timed(label, lambda: d.v(sql, args, uid))
            except Exception as e:  # noqa: BLE001 - every error is reported
                with lock:
                    errs.append(f"{label}: {type(e).__name__}: {str(e).splitlines()[0]}")
        d.c.close()

    ts = [threading.Thread(target=worker) for _ in range(THREADS)]
    t0 = time.perf_counter()
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    return out, (time.perf_counter() - t0) * 1000, errs


def msgs_since(mark):
    return db.q("select topic, event, private from realtime.messages where id > %s", (mark,))


def mark():
    return db.v("select coalesce(max(id), 0) from realtime.messages")


def summary(label, wall=None, n=None):
    ts = sorted(timings.get(label, []))
    if not ts:
        return f"{label}: no calls"
    p95 = ts[min(len(ts) - 1, int(len(ts) * 0.95))]
    rate = f", {n / (wall / 1000):.0f} calls/s" if wall and n else ""
    return (f"{label}: {len(ts)} calls, median {statistics.median(ts):.0f} ms, p95 {p95:.0f} ms, "
            f"slowest {ts[-1]:.0f} ms{rate}")


report, all_errs = [], []

# Scratch database only: close nights left open by earlier runs so the backstop sees just ours.
db.q("update dc_nights set status = 'cancelled', phase_ends_at = null, rematch_state = null "
     "where status in ('scheduled', 'lobby', 'live', 'paused') or rematch_state = 'voting'")

# --- Set up: 20 venues (10 Eastern, 10 Mountain), one night each, same start instant -----------
venues = [make_venue("dcsim_orl" if i % 2 == 0 else "dcsim_den") for i in range(VENUES)]
start = db.now + timedelta(minutes=30)
nights = [schedule(v[0], start=start) for v in venues]
check("20 nights in 2 time zones start at the same instant",
      len({str(night(n)["starts_at"]) for n in nights}) == 1
      and len({db.v("select venue_tz(%s)", (v[0],)) for v in venues}) == 2)
users = {n: make_users(PLAYERS, f"l{i}x") for i, n in enumerate(nights)}
for i, n in enumerate(nights):
    for u in users[n]:
        confirm_checkin(u, venues[i][0])

# Lobby opens: the backstop job does it with no phone or TV involved.
db.now = start - timedelta(minutes=5)
m0 = mark()
moved = db.v("select dc_advance_overdue()")
check("backstop job opens all 20 lobbies with nobody watching", moved == VENUES
      and all(night(n)["status"] == "lobby" for n in nights), f"moved {moved}")
tv_msgs = [r for r in msgs_since(m0) if r[0].startswith("dc_tv:")]
check("each change is also sent to the public TV topic dc_tv:<room code>",
      len(tv_msgs) >= VENUES and all(not r[2] for r in tv_msgs)
      and {r[0] for r in tv_msgs} == {"dc_tv:" + night(n)["room_code"] for n in nights})

# --- Everyone joins at once ---------------------------------------------------------------------
m0 = mark()
calls = [("select dc_join(%s,%s,%s,null)", (n, venues[i][1], venues[i][2]), u)
         for i, n in enumerate(nights) for u in users[n]]
res, wall, errs = burst("dc_join", calls)
all_errs += errs
check("800 players join, no errors", not errs and all(r and r.get("ok") for r in res),
      (errs or [r for r in res if not (r and r.get("ok"))])[:2])
join_msgs = msgs_since(m0)
report.append(summary("dc_join", wall, len(calls)))

# Advancer flag: the first 3 players by join time, nobody else.
n0 = nights[0]
order = [r[0] for r in db.q("select user_id::text from dc_players where night_id=%s order by joined_at, user_id", (n0,))]
flags = [state(n0, u)["advancer"] for u in order]
check("dc_state marks exactly the first 3 players as advancers", flags[:3] == [True] * 3 and not any(flags[3:]),
      str(flags[:6]))
db.q("update dc_players set left_at = now() where night_id=%s and user_id=%s", (n0, order[0]))
check("  ...and the 4th takes over when one of them leaves",
      state(n0, order[3])["advancer"] is True and state(n0, order[0])["advancer"] is False)
db.q("update dc_players set left_at = null where night_id=%s and user_id=%s", (n0, order[0]))

# Lobby reads while people join (each phone's first read + TVs every 10 s).
calls = [("select dc_state(%s)", (n,), u) for n in nights for u in users[n]] + \
        [("select dc_tv(%s)", (night(n)["room_code"],), None) for n in nights]
_, wall, errs = burst("dc_state (lobby)", calls)
all_errs += errs
report.append(summary("dc_state (lobby)", wall, len(calls)))


# --- Lobby ends in all 20 nights at once: 3 advancers + TV per night + the backstop -----------
def phase_end(label):
    """Every night's clock runs out at the same moment. Calls: 3 advancers and the TV per night
    call dc_advance (the 1st wins, the rest find nothing to do), then all 800 phones and 20 TVs
    read the new state. Returns messages sent."""
    db.now = max(to_dt(night(n)["phase_ends_at"]) for n in nights) + timedelta(seconds=1)
    m = mark()
    calls = []
    for n in nights:
        adv = [r[0] for r in db.q("select user_id::text from dc_players where night_id=%s and left_at is null "
                                  "order by joined_at, user_id limit 3", (n,))]
        calls += [("select dc_advance(%s)", (n,), u) for u in adv] + [("select dc_advance(%s)", (n,), None)]
    _, wall, errs = burst(f"dc_advance ({label})", calls)
    all_errs.extend(errs)
    report.append(summary(f"dc_advance ({label})", wall, len(calls)))
    sent = msgs_since(m)
    calls = [("select dc_state(%s)", (n,), u) for n in nights for u in users[n]] + \
            [("select dc_tv(%s)", (night(n)["room_code"],), None) for n in nights]
    _, wall, errs = burst(f"dc_state ({label})", calls)
    all_errs.extend(errs)
    report.append(summary(f"dc_state ({label})", wall, len(calls)))
    return sent


sent_start = phase_end("lobby -> round 1")
check("all 20 nights started, each exactly once (80 callers, 1 question opened per night)",
      all(night(n)["status"] == "live" and night(n)["q_no"] == 1 for n in nights)
      and all(db.v("select count(*) from dc_night_questions where night_id=%s", (n,)) == 1 for n in nights),
      str([night(n)["status"] for n in nights][:3]))

# --- Everyone writes a fake in the same few seconds ----------------------------------------------
m0 = mark()
calls = []
for n in nights:
    nq = night(n)["current_nq_id"]
    for u in [r[0] for r in db.q("select u::text from dc_active(%s) u", (nq,))]:
        calls.append(("select dc_submit_fake(%s,%s)", (nq, f"fake {u[:8]} {time.time_ns()}"), u))
res, wall, errs = burst("dc_submit_fake", calls)
all_errs += errs
check("800 fakes submitted at once, no errors", not errs and all(r and r.get("ok") for r in res),
      (errs or [r for r in res if not (r and r.get("ok"))])[:2])
write_msgs = msgs_since(m0)
report.append(summary("dc_submit_fake", wall, len(calls)))

prog = [r for r in write_msgs if r[1] == "progress" and r[0].startswith("dc_night:")]
check("progress messages are throttled: far fewer than one per answer, and each room's last one is sent",
      len(prog) < len(calls) / 4 and all(
          db.v("select count(*) from realtime.messages where id > %s and topic = %s and event = 'progress' "
               "and (payload->>'done')::int = (payload->>'of')::int", (m0, "dc_night:%s" % n)) >= 1 for n in nights),
      f"{len(prog)} progress messages for {len(calls)} answers")
# Everyone wrote, so each phase ends after the grace period: then it ends in all 20 nights at once.
sent_vote_end = phase_end("write -> vote")

# --- Backstop timing: all 20 overdue at once, nobody calling ---------------------------------------
db.now = max(to_dt(night(n)["phase_ends_at"]) for n in nights) + timedelta(seconds=6)
t0 = time.perf_counter()
moved = db.v("select dc_advance_overdue()")
backstop_ms = (time.perf_counter() - t0) * 1000
check("backstop advances all 20 overdue nights in one run", moved == VENUES, f"moved {moved}")
db.now += timedelta(seconds=1)
check("  ...and leaves nights that aren't due alone", db.v("select dc_advance_overdue()") == 0)

# --- Report ------------------------------------------------------------------------------------------
print("\n== Timings (scratch database on this machine, not Supabase hardware)")
for line in report:
    print(line)
print(f"dc_advance_overdue with 20 nights due: {backstop_ms:.0f} ms")


def fanout(rows, per_night_private, per_tv=1):
    priv = sum(1 for r in rows if r[0].startswith("dc_night:"))
    tv = sum(1 for r in rows if r[0].startswith("dc_tv:"))
    return priv, tv, priv * per_night_private + tv * per_tv


print("\n== Realtime messages (sent by the database x screens listening)")
for label, rows in (("800 joins", join_msgs), ("lobby -> round 1", sent_start), ("800 fakes", write_msgs),
                    ("write -> vote", sent_vote_end)):
    priv, tv, deliveries = fanout(rows, PLAYERS)
    print(f"{label}: {priv} to players' channels + {tv} to TV topics -> {deliveries} deliveries")
print(f"Connections at once: {VENUES * PLAYERS} phones + {VENUES} TVs = {VENUES * PLAYERS + VENUES}")

if all_errs:
    print("\n== Errors")
    for e in all_errs[:20]:
        print(e)
print(f"\n{len(FAILS)} failed" if FAILS else "\nall checks passed")
sys.exit(len(FAILS))
