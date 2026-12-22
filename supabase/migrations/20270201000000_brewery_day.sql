-- One "today" for everything at a brewery (Aubrey, Dec 22). DRAFT until applied.
-- Before: check-ins reset at midnight brewery time, trivia at 4 a.m. brewery time, Crack It at
-- midnight Pacific. A 1:17 a.m. check-in in Málaga counted as "today" for check-ins but as
-- "yesterday" for trivia and Crack It, so the games said "check in first" while check-in said
-- "already checked in today". The same gap hits Orlando between midnight and 4 a.m.
-- Now: a brewery day runs from 4 a.m. to 4 a.m. at the brewery's local time, for check-ins,
-- trivia, Crack It unlocks, Liebation and incentive redemptions (all go through these helpers).
-- Crack It's puzzle still changes at midnight Pacific for everyone; only the unlock moves.
-- Side effect: a visit that spans midnight Pacific (e.g. 8 p.m. to 3:30 a.m. Eastern) can unlock
-- two puzzles on one check-in.

create or replace function venue_day(p_venue text, p_at timestamptz default now())
returns date language sql stable security definer set search_path = public as $$
  select ((p_at at time zone venue_tz(p_venue)) - interval '4 hours')::date;
$$;

-- Trivia already used this rule; it now shares the helper.
create or replace function trivia_day(p_venue text, p_at timestamptz default now())
returns date language sql stable security definer set search_path = public as $$
  select venue_day(p_venue, p_at);
$$;

create or replace function checked_in_today(p_user uuid, p_venue text, p_at timestamptz default now())
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from checkins c
     where c.user_id = p_user and c.venue_id = p_venue and c.status = 'confirmed'
       and venue_day(p_venue, c.confirmed_at) = venue_day(p_venue, p_at));
$$;

-- Crack It unlocks with a check-in at this brewery today (brewery day), not "today in Los Angeles".
create or replace function crackit_checkin(p_user uuid, p_venue text)
returns bigint language sql stable security definer set search_path = public as $$
  select c.id from checkins c
   where c.user_id = p_user and c.venue_id = p_venue and c.status = 'confirmed'
     and venue_day(p_venue, coalesce(c.confirmed_at, c.created_at)) = venue_day(p_venue)
   order by c.confirmed_at desc nulls last limit 1;
$$;
revoke all on function crackit_checkin(uuid, text) from public, anon, authenticated;
