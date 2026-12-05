-- Weekly trivia themes: a name (and optional description) per week, announced ahead of time.
-- Loaded from the question bank's Themes tab with the questions. The app and TV board show this
-- week's theme and the next four weeks that have one.
create table if not exists trivia_themes (
  week_of     date primary key,              -- the Monday the theme's pool goes live
  theme       text not null check (length(trim(theme)) > 0),
  description text,
  loaded_at   timestamptz not null default now()
);
alter table trivia_themes enable row level security;   -- read through the functions below

create or replace function trivia_theme(p_week date) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('week_of', week_of, 'theme', theme, 'description', description)
    from trivia_themes where week_of = p_week;
$$;

create or replace function trivia_upcoming(p_week date) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('week_of', week_of, 'theme', theme, 'description', description)
                            order by week_of), '[]')
    from (select * from trivia_themes where week_of > p_week and week_of <= p_week + 28 order by week_of) t;
$$;

-- rows: [{week_of, theme, description}]. A row with an empty theme clears that week.
create or replace function trivia_load_themes(p_rows jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  n int := 0;
  x jsonb;
begin
  if not (is_admin() or coalesce(coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb->>'role' = 'service_role', false)) then
    raise exception 'not allowed';
  end if;
  for x in select * from jsonb_array_elements(p_rows) loop
    if coalesce(trim(x->>'theme'), '') = '' then
      delete from trivia_themes where week_of = (x->>'week_of')::date;
    else
      insert into trivia_themes (week_of, theme, description)
      values ((x->>'week_of')::date, trim(x->>'theme'), nullif(trim(coalesce(x->>'description', '')), ''))
      on conflict (week_of) do update
        set theme = excluded.theme, description = excluded.description, loaded_at = now();
    end if;
    n := n + 1;
  end loop;
  return jsonb_build_object('loaded', n);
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
    'theme', trivia_theme(wk),
    'upcoming', trivia_upcoming(wk),
    'champ', (select jsonb_build_object('week_of', w.week_of, 'city', trivia_city_name(p_venue))
                from trivia_winners(wk - 7, city) w where w.venue_id = p_venue));
end;
$$;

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
    'theme', trivia_theme(wk), 'upcoming', trivia_upcoming(wk),
    'top', coalesce((select jsonb_agg(x order by x.best desc) from (
        select best, coalesce(trivia_label(user_id), 'Crackem player') as name
          from trivia_bests(wk, city) where venue_id = p_venue order by best desc limit 10) x), '[]'));
end;
$$;

revoke execute on function trivia_theme(date), trivia_upcoming(date) from public, anon, authenticated;
revoke execute on function trivia_load_themes(jsonb) from public, anon;
grant execute on function trivia_load_themes(jsonb) to authenticated;
grant execute on function trivia_status(text), trivia_tv(text) to anon, authenticated;
