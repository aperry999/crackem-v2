-- Trivia pacing (Aubrey, 2026-12-06): read the question first (3 s before the answers and clock),
-- a "Did you know" fun fact on the reveal, a halftime check-in after question 5, no repeat
-- questions for a player within a week until the pool runs out, a staff activity view, and a
-- second round each day (see below).
alter table trivia_questions add column if not exists fact text;

-- Second round (Aubrey, 2026-12-06): two rounds a day per taproom; round 2 opens a staff-set
-- number of minutes (default 15) after round 1 ends. Best round of the week still counts.
alter table trivia_rounds add column if not exists round_no smallint not null default 1 check (round_no in (1, 2));
alter table trivia_rounds drop constraint if exists trivia_rounds_user_id_venue_id_play_day_key;
do $$ begin
  alter table trivia_rounds add constraint trivia_rounds_day_round_key unique (user_id, venue_id, play_day, round_no);
exception when duplicate_table or duplicate_object then null; end $$;

create or replace function trivia_round2_minutes() returns int
language sql stable security definer set search_path = public as $$
  select coalesce((select nullif(value, '')::int from app_config where key = 'trivia_round2_minutes'), 15);
$$;

create or replace function admin_set_trivia_round2(p_minutes int)
returns int
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if p_minutes is null or p_minutes < 0 or p_minutes > 240 then raise exception 'minutes must be 0 to 240'; end if;
  insert into app_config (key, value) values ('trivia_round2_minutes', p_minutes::text)
    on conflict (key) do update set value = excluded.value;
  return p_minutes;
end;
$$;

   -- the Sheet's "Fun fact" column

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
    insert into trivia_questions (week_of, category, question, correct, wrong, difficulty, retired, fact)
    values ((x->>'week_of')::date, x->>'category', trim(x->>'question'), trim(x->>'correct'),
            array(select trim(w) from jsonb_array_elements_text(x->'wrong') w), x->>'difficulty',
            coalesce(x->>'status', 'Live') = 'Retired', nullif(trim(coalesce(x->>'fact', '')), ''))
    on conflict (week_of, question) do update
      set category = excluded.category, correct = excluded.correct, wrong = excluded.wrong,
          difficulty = excluded.difficulty, retired = excluded.retired, fact = excluded.fact, loaded_at = now();
    n := n + 1;
  end loop;
  return jsonb_build_object('loaded', n,
    'weeks', (select jsonb_object_agg(week_of, c) from (
       select week_of, count(*) c from trivia_questions
        where not retired and week_of in (select distinct (y->>'week_of')::date from jsonb_array_elements(p_rows) y)
        group by week_of) w));
end;
$$;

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
  done int;
  last_end timestamptz;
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
  -- Two rounds a day per taproom: round 2 opens trivia_round2_minutes after round 1 ends.
  select count(*), max(coalesce(finished_at, started_at + interval '4 minutes')) into done, last_end
    from trivia_rounds where user_id = uid and venue_id = p_venue and play_day = trivia_day(p_venue);
  if done >= 2 then return jsonb_build_object('ok', false, 'reason', 'played_today'); end if;
  if done = 1 and now() < last_end + make_interval(mins => trivia_round2_minutes()) then
    return jsonb_build_object('ok', false, 'reason', 'round2_wait',
      'ready_at', last_end + make_interval(mins => trivia_round2_minutes()));
  end if;
  insert into trivia_rounds (user_id, venue_id, city_key, week_of, play_day, round_no)
  values (uid, p_venue, trivia_city_key(p_venue), wk, trivia_day(p_venue), done + 1)
  on conflict (user_id, venue_id, play_day, round_no) do nothing
  returning id into rid;
  if rid is null then return jsonb_build_object('ok', false, 'reason', 'played_today'); end if;
  -- Questions this player hasn't been served this week come first; repeats only once the pool runs out.
  for q in select tq.* from trivia_questions tq
            where tq.week_of = wk and not tq.retired
            order by exists (select 1 from trivia_answers sa join trivia_rounds sr on sr.id = sa.round_id
                              where sr.user_id = uid and sr.week_of = wk and sr.id <> rid
                                and sa.question_id = tq.id), random()
            limit 10 loop
    k := k + 1;
    select array_agg(o order by random()) into opts from unnest(q.wrong || q.correct) o;
    insert into trivia_answers (round_id, n, question_id, options, right_index)
    values (rid, k, q.id, opts, array_position(opts, q.correct) - 1);
  end loop;
  return jsonb_build_object('ok', true, 'round', rid, 'round_no', done + 1);
end;
$$;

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
  -- Read first: the question shows alone for 3 s; the answers and the 15 s clock start after.
  if a.served_at is null then
    update trivia_answers set served_at = now() + interval '3 seconds'
     where round_id = p_round and n = a.n returning * into a;
  end if;
  select * into q from trivia_questions where id = a.question_id;
  if now() < a.served_at then
    return jsonb_build_object('done', false, 'n', a.n, 'category', q.category, 'question', q.question,
      'options', null, 'read_ms', ceil(extract(epoch from a.served_at - now()) * 1000)::int, 'ms_left', 15000);
  end if;
  return jsonb_build_object('done', false, 'n', a.n, 'category', q.category, 'question', q.question,
    'options', to_jsonb(a.options), 'read_ms', 0,
    'ms_left', least(15000, greatest(0, 15000 - (extract(epoch from now() - a.served_at) * 1000)::int)));
end;
$$;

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
  if not found or a.served_at is null or now() < a.served_at then raise exception 'not served'; end if;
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
  return jsonb_build_object('right_index', a.right_index, 'points', pts, 'score', r.score,
    'fact', (select fact from trivia_questions where id = a.question_id));
end;
$$;

-- Halftime: score so far and where it would rank among this week's players here.
create or replace function trivia_halftime(p_round bigint)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  r trivia_rounds;
begin
  select * into r from trivia_rounds where id = p_round and user_id = auth.uid();
  if not found then raise exception 'not your round'; end if;
  return jsonb_build_object('score', r.score, 'correct', r.correct,
    'rank_here', 1 + (select count(*) from trivia_bests(r.week_of, r.city_key) b
                        where b.venue_id = r.venue_id and b.user_id <> r.user_id and b.best > r.score),
    'players_here', 1 + (select count(*) from trivia_bests(r.week_of, r.city_key) b
                          where b.venue_id = r.venue_id and b.user_id <> r.user_id));
end;
$$;

-- Staff: is trivia being played? Rounds and players per day (Eastern) and per brewery.
create or replace function trivia_activity(p_days int default 14)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  since timestamptz := now() - make_interval(days => greatest(1, least(p_days, 90)));
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  return jsonb_build_object(
    'days', coalesce((select jsonb_agg(d order by d.day desc) from (
        select (r.started_at at time zone 'America/New_York')::date as day, count(*) as rounds,
               count(distinct r.user_id) as players, count(distinct r.venue_id) as venues,
               count(*) filter (where r.finished_at is not null) as finished, round(avg(r.score)) as avg_score
          from trivia_rounds r where r.started_at >= since group by 1) d), '[]'),
    'venues', coalesce((select jsonb_agg(x order by x.rounds desc) from (
        select r.venue_id, v.name, v.test_owner is not null as test, count(*) as rounds,
               count(distinct r.user_id) as players, max(r.started_at) as last_played
          from trivia_rounds r join venues v on v.id = r.venue_id
         where r.started_at >= since group by r.venue_id, v.name, v.test_owner limit 50) x), '[]'),
    'totals', (select jsonb_build_object('rounds', count(*), 'players', count(distinct user_id),
                 'venues', count(distinct venue_id)) from trivia_rounds where started_at >= since));
end;
$$;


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
  today int;
  last_end timestamptz;
begin
  if not flag_on('trivia') or wk is null then return null; end if;
  select * into st from trivia_standings(wk, city) s where s.venue_id = p_venue;
  select count(*) filter (where rank is not null) into ranked from trivia_standings(wk, city);
  select max(score) as best into me from trivia_rounds
   where user_id = uid and venue_id = p_venue and week_of = wk;
  select count(*), max(coalesce(finished_at, started_at + interval '4 minutes')) into today, last_end
    from trivia_rounds where user_id = uid and venue_id = p_venue and play_day = trivia_day(p_venue);
  played := today >= 2;
  return jsonb_build_object(
    'week_of', wk,
    'city', trivia_city_name(p_venue),
    'checked_in', uid is not null and trivia_checked_in(uid, p_venue),
    'played_today', played,
    'rounds_today', today,
    'round2_at', case when today = 1 then last_end + make_interval(mins => trivia_round2_minutes()) end,
    'round2_minutes', trivia_round2_minutes(),
    'has_pool', (select count(*) >= 10 from trivia_questions where week_of = wk and not retired),
    'my_best', me.best,
    'players', coalesce(st.players, 0),
    'score', st.score,
    'city_rank', st.rank,
    'city_ranked', ranked,
    'prize', (select prize from venue_trivia where venue_id = p_venue),
    'needs_name', uid is not null and not exists (
      select 1 from profiles where id = uid and (trivia_hidden or coalesce(trivia_name, display_name) is not null)),
    'theme', trivia_theme(wk),
    'upcoming', trivia_upcoming(wk),
    'champ', (select jsonb_build_object('week_of', w.week_of, 'city', trivia_city_name(p_venue))
                from trivia_winners(wk - 7, city) w where w.venue_id = p_venue));
end;
$$;

revoke execute on function trivia_halftime(bigint), trivia_activity(int), admin_set_trivia_round2(int) from public, anon;
grant execute on function trivia_halftime(bigint), trivia_activity(int), admin_set_trivia_round2(int) to authenticated;
grant execute on function trivia_round2_minutes() to anon, authenticated;
grant execute on function trivia_status(text) to anon, authenticated;
