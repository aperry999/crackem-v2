-- Trivia pacing (Aubrey, 2026-12-06): read the question first (3 s before the answers and clock),
-- a "Did you know" fun fact on the reveal, a halftime check-in after question 5, no repeat
-- questions for a player within a week until the pool runs out, and a staff activity view.
alter table trivia_questions add column if not exists fact text;   -- the Sheet's "Fun fact" column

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
  return jsonb_build_object('ok', true, 'round', rid);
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

revoke execute on function trivia_halftime(bigint), trivia_activity(int) from public, anon;
grant execute on function trivia_halftime(bigint), trivia_activity(int) to authenticated;
