-- Anytime Trivia (Aubrey, Dec 5). Anyone checked in at a brewery can play one 10-question round
-- there per day. Scores count for that taproom; taprooms compete in weekly city standings.
--
-- Rules, all enforced here:
-- * Play needs a check-in at this brewery today (a running timer counts) and a fresh, real
--   location within 150 m.
-- * One round per user per taproom per "trivia day": 4:00 a.m. to 4:00 a.m. brewery local time.
-- * Week = the pool that goes live Monday 4:00 a.m. local; trivia_questions.week_of is that Monday.
-- * The server hands out one question at a time and times it: 100 for a right answer plus
--   round(50 x seconds left / 15); 0 after 15 s. Answers never leave the server before you answer.
-- * A player's score at a taproom for the week is their best round there. Taproom score = average
--   of its top 10 players. City standings rank taprooms with at least 5 players.
-- * "City" = the nightly market for our cities, else the brewery's town + state.
-- * Rounds carry crew_id (null) so crews can be added later without reshaping scores.
-- Behind flag 'trivia' (admins only to start).

insert into flags (key, enabled) values ('trivia', false) on conflict (key) do nothing;
insert into flag_users (key, user_id) select 'trivia', user_id from admins on conflict do nothing;

-- Questions -----------------------------------------------------------------------------------
create table if not exists trivia_questions (
  id          bigint generated always as identity primary key,
  week_of     date not null,                 -- the Monday the pool goes live
  category    text not null,
  question    text not null,
  correct     text not null,
  wrong       text[] not null check (array_length(wrong, 1) = 3),
  difficulty  text,
  retired     boolean not null default false,  -- Status "Retired" in the Sheet: out of the pool
  loaded_at   timestamptz not null default now(),
  unique (week_of, question)
);
alter table trivia_questions add column if not exists retired boolean not null default false;
alter table trivia_questions enable row level security;   -- no direct reads: answers stay here

-- Per-brewery settings: an optional weekly prize for the top player (never alcohol).
create table if not exists venue_trivia (
  venue_id    text primary key references venues(id) on delete cascade,
  prize       text,
  updated_at  timestamptz not null default now()
);
alter table venue_trivia enable row level security;

-- Name on the boards: first name + last initial, or hidden.
alter table profiles add column if not exists trivia_name text;
alter table profiles add column if not exists trivia_hidden boolean not null default false;

-- Rounds and answers --------------------------------------------------------------------------
create table if not exists trivia_rounds (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references auth.users(id) on delete cascade,
  venue_id    text not null references venues(id) on delete cascade,
  city_key    text not null,
  week_of     date not null,
  play_day    date not null,
  crew_id     bigint,                        -- later: crews
  started_at  timestamptz not null default now(),
  finished_at timestamptz,
  score       int not null default 0,
  correct     int not null default 0,
  unique (user_id, venue_id, play_day)
);
create index if not exists trivia_rounds_week_idx on trivia_rounds (week_of, venue_id, score desc);
create index if not exists trivia_rounds_city_idx on trivia_rounds (week_of, city_key);
alter table trivia_rounds enable row level security;
drop policy if exists "own rounds" on trivia_rounds;
create policy "own rounds" on trivia_rounds for select using (user_id = auth.uid());

create table if not exists trivia_answers (
  round_id    bigint not null references trivia_rounds(id) on delete cascade,
  n           int not null check (n between 1 and 10),
  question_id bigint not null references trivia_questions(id),
  options     text[] not null,               -- shuffled for this player
  right_index int not null,
  served_at   timestamptz,
  answered_at timestamptz,
  choice      int,                           -- null = timed out
  points      int,
  primary key (round_id, n)
);
alter table trivia_answers enable row level security;

-- Time helpers --------------------------------------------------------------------------------
create or replace function venue_tz(p_venue text) returns text
language sql stable security definer set search_path = public as $$
  select coalesce(nullif(m.tz, 'UTC'), 'America/New_York')
    from venues v join markets m on m.id = v.market_id where v.id = p_venue;
$$;

-- The trivia day: 4 a.m. to 4 a.m. local.
create or replace function trivia_day(p_venue text, p_at timestamptz default now()) returns date
language sql stable security definer set search_path = public as $$
  select ((p_at at time zone venue_tz(p_venue)) - interval '4 hours')::date;
$$;

-- The week's Monday, switching at Monday 4 a.m. local.
create or replace function trivia_week(p_venue text, p_at timestamptz default now()) returns date
language sql stable security definer set search_path = public as $$
  select (date_trunc('week', ((p_at at time zone venue_tz(p_venue)) - interval '4 hours')))::date;
$$;

-- Which city's standings a brewery plays in.
create or replace function trivia_city_key(p_venue text) returns text
language sql stable security definer set search_path = public as $$
  select case when v.market_id like 'us-%' or v.market_id = 'test'
              then 'town:' || lower(coalesce(v.town, '?')) || ',' || lower(coalesce(v.state, '?'))
              else v.market_id end
    from venues v where v.id = p_venue;
$$;

create or replace function trivia_city_name(p_venue text) returns text
language sql stable security definer set search_path = public as $$
  select case when v.market_id like 'us-%' or v.market_id = 'test'
              then coalesce(v.town, 'Your area') else m.name end
    from venues v join markets m on m.id = v.market_id where v.id = p_venue;
$$;

-- "Ana R." from what they typed (or their display name); null if hidden or none.
create or replace function trivia_label(p_user uuid) returns text
language sql stable security definer set search_path = public as $$
  select case when p.trivia_hidden then null
              else nullif(trim(
                split_part(trim(coalesce(p.trivia_name, p.display_name, '')), ' ', 1) || ' ' ||
                coalesce(nullif(left(split_part(trim(coalesce(p.trivia_name, p.display_name, '')), ' ', 2), 1), '') || '.', '')
              ), '') end
    from profiles p where p.id = p_user;
$$;

-- Weekly numbers ------------------------------------------------------------------------------
-- Each player's best round per taproom for a week.
create or replace function trivia_bests(p_week date, p_city text)
returns table (venue_id text, user_id uuid, best int)
language sql stable security definer set search_path = public as $$
  select r.venue_id, r.user_id, max(r.score)
    from trivia_rounds r
    join venues v on v.id = r.venue_id and v.test_owner is null
   where r.week_of = p_week and r.city_key = p_city
   group by r.venue_id, r.user_id;
$$;

-- Taproom scores for a city and week: average of top 10 bests; ranked if 5+ players.
create or replace function trivia_standings(p_week date, p_city text)
returns table (venue_id text, name text, score int, players int, rank int)
language sql stable security definer set search_path = public as $$
  with b as (
    select venue_id, best, row_number() over (partition by venue_id order by best desc) as k,
           count(*) over (partition by venue_id) as players
      from trivia_bests(p_week, p_city)
  ), t as (
    select venue_id, round(avg(best) filter (where k <= 10))::int as score, max(players)::int as players
      from b group by venue_id
  )
  select t.venue_id, v.name, t.score, t.players,
         case when t.players >= 5
              then (rank() over (order by (t.players >= 5) desc, t.score desc))::int end
    from t join venues v on v.id = t.venue_id
   order by (t.players >= 5) desc, t.score desc;
$$;

-- Player-facing -------------------------------------------------------------------------------
-- Checked in here now: a check-in confirmed this trivia day, or a timer still running.
create or replace function trivia_checked_in(p_user uuid, p_venue text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from checkins c
     where c.user_id = p_user and c.venue_id = p_venue
       and ((c.status = 'confirmed' and trivia_day(p_venue, c.confirmed_at) = trivia_day(p_venue))
         or (c.status = 'pending' and c.created_at > now() - interval '3 hours')));
$$;

-- The trivia card on a brewery page. Null when trivia is off for this person.
create or replace function trivia_status(p_venue text)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  wk date := trivia_week(p_venue);
  city text := trivia_city_key(p_venue);
  me record;
  st record;
  ranked int;
  played boolean;
begin
  if not flag_on('trivia') or wk is null then return null; end if;
  select * into st from trivia_standings(wk, city) s where s.venue_id = p_venue;
  select count(*) filter (where rank is not null) into ranked from trivia_standings(wk, city);
  select max(score) as best into me from trivia_rounds
   where user_id = uid and venue_id = p_venue and week_of = wk;
  played := exists (select 1 from trivia_rounds where user_id = uid and venue_id = p_venue
                                                   and play_day = trivia_day(p_venue));
  return jsonb_build_object(
    'week_of', wk,
    'city', trivia_city_name(p_venue),
    'checked_in', uid is not null and trivia_checked_in(uid, p_venue),
    'played_today', played,
    'has_pool', (select count(*) >= 10 from trivia_questions where week_of = wk and not retired),
    'my_best', me.best,
    'players', coalesce(st.players, 0),
    'score', st.score,
    'city_rank', st.rank,
    'city_ranked', ranked,
    'prize', (select prize from venue_trivia where venue_id = p_venue),
    'needs_name', uid is not null and not exists (
      select 1 from profiles where id = uid and (trivia_hidden or coalesce(trivia_name, display_name) is not null)),
    'champ', (select jsonb_build_object('week_of', w.week_of, 'city', trivia_city_name(p_venue))
                from trivia_winners(wk - 7, city) w where w.venue_id = p_venue));
end;
$$;

-- Last week's winner per city (and the top player at each taproom).
create or replace function trivia_winners(p_week date, p_city text)
returns table (week_of date, venue_id text, name text, score int, players int)
language sql stable security definer set search_path = public as $$
  select p_week, s.venue_id, s.name, s.score, s.players
    from trivia_standings(p_week, p_city) s where s.rank = 1 limit 1;
$$;

-- Start a round: 10 random questions from this week's pool, answers shuffled per player.
create or replace function trivia_start(p_venue text, p_lat double precision, p_lon double precision,
                                        p_mocked boolean default false)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  v venues;
  wk date := trivia_week(p_venue);
  rid bigint;
  q record;
  k int := 0;
  opts text[];
begin
  if uid is null then return jsonb_build_object('ok', false, 'reason', 'signed_out'); end if;
  if not flag_on('trivia') then return jsonb_build_object('ok', false, 'reason', 'off'); end if;
  select * into v from venues where id = p_venue;
  if not found then return jsonb_build_object('ok', false, 'reason', 'unknown'); end if;
  if p_mocked then return jsonb_build_object('ok', false, 'reason', 'mock_location'); end if;
  if not trivia_checked_in(uid, p_venue) then return jsonb_build_object('ok', false, 'reason', 'not_checked_in'); end if;
  if v.location is null or p_lat is null or p_lon is null
     or st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) > 150 then
    return jsonb_build_object('ok', false, 'reason', 'too_far');
  end if;
  if (select count(*) from trivia_questions where week_of = wk and not retired) < 10 then
    return jsonb_build_object('ok', false, 'reason', 'no_questions');
  end if;
  insert into trivia_rounds (user_id, venue_id, city_key, week_of, play_day)
  values (uid, p_venue, trivia_city_key(p_venue), wk, trivia_day(p_venue))
  on conflict (user_id, venue_id, play_day) do nothing
  returning id into rid;
  if rid is null then return jsonb_build_object('ok', false, 'reason', 'played_today'); end if;
  for q in select * from trivia_questions where week_of = wk and not retired order by random() limit 10 loop
    k := k + 1;
    select array_agg(o order by random()) into opts from unnest(q.wrong || q.correct) o;
    insert into trivia_answers (round_id, n, question_id, options, right_index)
    values (rid, k, q.id, opts, array_position(opts, q.correct) - 1);
  end loop;
  return jsonb_build_object('ok', true, 'round', rid);
end;
$$;

-- The next question. The 15 seconds start when it's first handed out and keep running.
create or replace function trivia_next(p_round bigint)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  a trivia_answers;
  q trivia_questions;
begin
  if not exists (select 1 from trivia_rounds where id = p_round and user_id = auth.uid()) then
    raise exception 'not your round';
  end if;
  -- An earlier question whose time ran out while away counts as a timeout.
  update trivia_answers set answered_at = served_at + interval '15 seconds', points = 0
   where round_id = p_round and served_at is not null and answered_at is null
     and served_at < now() - interval '16 seconds';
  select * into a from trivia_answers where round_id = p_round and answered_at is null order by n limit 1;
  if not found then return jsonb_build_object('done', true); end if;
  if a.served_at is null then
    update trivia_answers set served_at = now() where round_id = p_round and n = a.n returning * into a;
  end if;
  select * into q from trivia_questions where id = a.question_id;
  return jsonb_build_object('done', false, 'n', a.n, 'category', q.category, 'question', q.question,
    'options', to_jsonb(a.options),
    'ms_left', greatest(0, 15000 - (extract(epoch from now() - a.served_at) * 1000)::int));
end;
$$;

-- Answer (p_choice null = ran out of time). Points come from the server's own clock,
-- less half a second for the network.
create or replace function trivia_answer(p_round bigint, p_n int, p_choice int)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  a trivia_answers;
  secs numeric;
  pts int := 0;
  r trivia_rounds;
begin
  select * into r from trivia_rounds where id = p_round and user_id = auth.uid();
  if not found then raise exception 'not your round'; end if;
  select * into a from trivia_answers where round_id = p_round and n = p_n for update;
  if not found or a.served_at is null then raise exception 'not served'; end if;
  if a.answered_at is not null then
    return jsonb_build_object('right_index', a.right_index, 'points', a.points, 'score', r.score, 'repeat', true);
  end if;
  secs := greatest(0, extract(epoch from now() - a.served_at) - 0.5);
  if p_choice is not null and p_choice = a.right_index and secs <= 15 then
    pts := 100 + round(50 * (15 - secs) / 15)::int;
  end if;
  update trivia_answers set answered_at = now(), choice = p_choice, points = pts
   where round_id = p_round and n = p_n;
  update trivia_rounds set score = score + pts, correct = correct + (pts > 0)::int,
         finished_at = case when p_n = 10 then now() else finished_at end
   where id = p_round returning * into r;
  return jsonb_build_object('right_index', a.right_index, 'points', pts, 'score', r.score);
end;
$$;

-- Results: score, X of 10, rank at this taproom, the taproom's city rank before and after.
create or replace function trivia_result(p_round bigint)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  r trivia_rounds;
  here_rank int;
  here_n int;
  after_rank int;
  before_rank int;
  best_before int;
begin
  select * into r from trivia_rounds where id = p_round and user_id = auth.uid();
  if not found then raise exception 'not your round'; end if;
  select max(score) into best_before from trivia_rounds
   where user_id = r.user_id and venue_id = r.venue_id and week_of = r.week_of and id <> r.id;
  with b as (select user_id, best from trivia_bests(r.week_of, r.city_key) where venue_id = r.venue_id)
  select 1 + count(*) filter (where best > greatest(r.score, coalesce(best_before, 0))), count(*)
    into here_rank, here_n from b;
  select rank into after_rank from trivia_standings(r.week_of, r.city_key) where venue_id = r.venue_id;
  -- Before this round: the same standings with this player's best as it was.
  with b as (
    select venue_id, case when venue_id = r.venue_id and user_id = r.user_id then best_before else best end as best
      from trivia_bests(r.week_of, r.city_key)
  ), k as (
    select venue_id, best, row_number() over (partition by venue_id order by best desc) as k,
           count(*) over (partition by venue_id) as players
      from b where best is not null
  ), t as (
    select venue_id, avg(best) filter (where k <= 10) as score, max(players) as players from k group by venue_id
  ), s as (
    select venue_id, case when players >= 5 then rank() over (order by (players >= 5) desc, score desc) end as rk from t
  )
  select rk into before_rank from s where venue_id = r.venue_id;
  return jsonb_build_object('score', r.score, 'correct', r.correct, 'new_best', r.score > coalesce(best_before, -1),
    'here_rank', here_rank, 'here_players', here_n, 'city_rank', after_rank, 'city_rank_before', before_rank,
    'city', trivia_city_name(r.venue_id));
end;
$$;

-- Boards: a taproom's top 10 this week (and where you are), and its city's standings.
create or replace function trivia_board(p_venue text, p_week date default null)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  wk date := coalesce(p_week, trivia_week(p_venue));
  city text := trivia_city_key(p_venue);
begin
  return jsonb_build_object(
    'week_of', wk, 'city', trivia_city_name(p_venue),
    'hidden', coalesce((select trivia_hidden from profiles where id = auth.uid()), false),
    'top', coalesce((select jsonb_agg(x order by x.rank) from (
        select rank() over (order by best desc)::int as rank, best,
               coalesce(trivia_label(user_id), 'Crackem player') as name, user_id = auth.uid() as me
          from trivia_bests(wk, city) where venue_id = p_venue order by best desc limit 10) x), '[]'),
    'me', (select jsonb_build_object('rank', x.rank, 'best', x.best) from (
        select user_id, best, rank() over (order by best desc)::int as rank
          from trivia_bests(wk, city) where venue_id = p_venue) x where x.user_id = auth.uid()),
    'standings', coalesce((select jsonb_agg(to_jsonb(s) || jsonb_build_object('here', s.venue_id = p_venue))
        from trivia_standings(wk, city) s), '[]'));
end;
$$;

-- Public TV view (no login): taproom top 10, city rank, prize.
create or replace function trivia_tv(p_venue text)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  wk date := trivia_week(p_venue);
  city text := trivia_city_key(p_venue);
  st record;
begin
  if not exists (select 1 from venues where id = p_venue and test_owner is null and status = 'active') then
    return null;
  end if;
  select * into st from trivia_standings(wk, city) s where s.venue_id = p_venue;
  return jsonb_build_object(
    'venue', (select name from venues where id = p_venue), 'city', trivia_city_name(p_venue), 'week_of', wk,
    'city_rank', st.rank, 'players', coalesce(st.players, 0), 'score', st.score,
    'prize', (select prize from venue_trivia where venue_id = p_venue),
    'top', coalesce((select jsonb_agg(x order by x.best desc) from (
        select best, coalesce(trivia_label(user_id), 'Crackem player') as name
          from trivia_bests(wk, city) where venue_id = p_venue order by best desc limit 10) x), '[]'));
end;
$$;

-- Your name on the boards.
create or replace function trivia_set_name(p_name text, p_hidden boolean)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'signed out'; end if;
  if p_name is not null and length(trim(p_name)) > 40 then raise exception 'too long'; end if;
  insert into profiles (id, trivia_name, trivia_hidden) values (auth.uid(), nullif(trim(p_name), ''), p_hidden)
  -- A null name keeps the one already saved (so hide/show doesn't lose it).
  on conflict (id) do update set trivia_name = coalesce(excluded.trivia_name, profiles.trivia_name),
                                 trivia_hidden = excluded.trivia_hidden;
end;
$$;

-- Staff ---------------------------------------------------------------------------------------
-- Load a week's Live questions (replaces that week's pool unless rounds already used it).
-- p_rows: [{"week_of","category","question","correct","wrong":[3],"difficulty"}]
create or replace function trivia_load_questions(p_rows jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  n int := 0;
  x jsonb;
begin
  -- Staff in the app, or the weekly loader with the service key.
  if not (is_admin() or coalesce(coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb->>'role' = 'service_role', false)) then
    raise exception 'not allowed';
  end if;
  for x in select * from jsonb_array_elements(p_rows) loop
    insert into trivia_questions (week_of, category, question, correct, wrong, difficulty, retired)
    values ((x->>'week_of')::date, x->>'category', trim(x->>'question'), trim(x->>'correct'),
            array(select trim(w) from jsonb_array_elements_text(x->'wrong') w), x->>'difficulty',
            coalesce(x->>'status', 'Live') = 'Retired')
    on conflict (week_of, question) do update
      set category = excluded.category, correct = excluded.correct, wrong = excluded.wrong,
          difficulty = excluded.difficulty, retired = excluded.retired, loaded_at = now();
    n := n + 1;
  end loop;
  return jsonb_build_object('loaded', n,
    'weeks', (select jsonb_object_agg(week_of, c) from (
       select week_of, count(*) c from trivia_questions
        where not retired and week_of in (select distinct (y->>'week_of')::date from jsonb_array_elements(p_rows) y)
        group by week_of) w));
end;
$$;

-- Prize a brewery puts up for its weekly top player (blank = none).
create or replace function admin_set_trivia_prize(p_venue text, p_prize text)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  insert into venue_trivia (venue_id, prize) values (p_venue, nullif(trim(p_prize), ''))
  on conflict (venue_id) do update set prize = excluded.prize, updated_at = now();
end;
$$;

-- Weekly report: winners per city, top player per taproom, and non-partner taprooms with players.
create or replace function trivia_week_report(p_week date)
returns table (city_key text, venue_id text, venue text, tier text, players int, score int,
               city_rank int, top_player text, top_score int, admin_email text)
language sql stable security definer set search_path = public as $$
  select r.city_key, s.venue_id, s.name, v.tier::text, s.players, s.score, s.rank,
         coalesce(trivia_label(t.user_id), 'Crackem player'), t.best, v.admin_email
    from (select distinct city_key from trivia_rounds where week_of = p_week) r
    cross join lateral trivia_standings(p_week, r.city_key) s
    join venues v on v.id = s.venue_id
    left join lateral (select user_id, best from trivia_bests(p_week, r.city_key) b
                        where b.venue_id = s.venue_id order by best desc limit 1) t on true
   order by r.city_key, s.rank nulls last, s.score desc;
$$;

grant execute on function trivia_status(text), trivia_board(text, date), trivia_tv(text) to anon, authenticated;
grant execute on function trivia_start(text, double precision, double precision, boolean),
  trivia_next(bigint), trivia_answer(bigint, int, int), trivia_result(bigint),
  trivia_set_name(text, boolean), trivia_load_questions(jsonb), admin_set_trivia_prize(text, text) to authenticated;
revoke execute on function trivia_week_report(date), trivia_bests(date, text), trivia_standings(date, text),
  trivia_winners(date, text), trivia_checked_in(uuid, text), trivia_label(uuid) from public, anon, authenticated;
