-- Nicknames on leaderboards (Aubrey, 2026-12-12).
-- Players pick how they appear on boards: a unique nickname, first name + last initial, or hidden.
-- trivia_hidden stays the "hidden" switch; board_name says nickname vs name when shown.

alter table profiles add column if not exists nickname text;
alter table profiles add column if not exists board_name text not null default 'name';
do $$ begin
  alter table profiles add constraint profiles_board_name_check check (board_name in ('name', 'nickname'));
exception when duplicate_object then null; end $$;
-- Unique ignoring case and spaces at the ends ("Hop Head" = "hop head").
create unique index if not exists profiles_nickname_unique on profiles (lower(trim(nickname))) where nickname is not null;

-- Why a nickname can't be used, or null if it's fine (doesn't check whether it's taken).
create or replace function nickname_problem(p text) returns text
language plpgsql immutable set search_path = public as $$
declare
  n text := lower(regexp_replace(coalesce(p, ''), '[^a-zA-Z0-9]', '', 'g'));
  w text;
begin
  if p is null or length(trim(p)) < 3 then return 'Use at least 3 characters.'; end if;
  if length(trim(p)) > 20 then return 'Use 20 characters or fewer.'; end if;
  if trim(p) !~ '^[A-Za-z0-9][A-Za-z0-9 _.-]*$' then
    return 'Use letters, numbers, spaces, dots, dashes or underscores, starting with a letter or number.';
  end if;
  -- Basic filter only; staff can clear a nickname (admin_clear_nickname).
  -- Anywhere in the name (squashed): words with no innocent use inside other words.
  foreach w in array array['crackem','fuck','shit','cunt','nigg','faggot','whore','slut','nazi','hitler',
    'retard','twat','porn','pussy','bitch','wank'] loop
    if position(w in n) > 0 then return 'Please pick a different nickname.'; end if;
  end loop;
  -- Whole words only, since they appear inside ordinary words (grape, spicy, Hancock, Sussex).
  if exists (select 1 from regexp_split_to_table(lower(p), '[^a-z0-9]+') t(tok)
             where tok = any (array['admin','staff','moderator','support','official','dick','cock','rape',
               'spic','chink','kike','sex','penis','fag','fags','vagina','cum'])) then
    return 'Please pick a different nickname.';
  end if;
  return null;
end $$;

create or replace function nickname_available(p_nickname text) returns boolean
language sql stable security definer set search_path = public as $$
  select nickname_problem(p_nickname) is null and not exists (
    select 1 from profiles where lower(trim(nickname)) = lower(trim(p_nickname))
      and id is distinct from auth.uid());
$$;

-- What the You page shows.
create or replace function my_board_name() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'mode', case when p.trivia_hidden then 'hidden' else coalesce(p.board_name, 'name') end,
    'nickname', p.nickname,
    'name', coalesce(p.trivia_name, p.display_name),
    'shown_as', trivia_label(auth.uid()))
  from (select auth.uid() as id) me left join profiles p on p.id = me.id;
$$;

-- Save how you appear. p_mode: nickname | name | hidden. A null nickname/name keeps the saved one.
create or replace function set_board_name(p_mode text, p_nickname text, p_name text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  nick text := nullif(trim(coalesce(p_nickname, '')), '');
  nm text := nullif(trim(coalesce(p_name, '')), '');
  cur profiles%rowtype;
  why text;
begin
  if uid is null then raise exception 'signed out'; end if;
  if p_mode not in ('nickname', 'name', 'hidden') then raise exception 'bad mode'; end if;
  if nm is not null and length(nm) > 40 then raise exception 'Name is too long.'; end if;
  if nick is not null then
    why := nickname_problem(nick);
    if why is not null then raise exception '%', why; end if;
    if exists (select 1 from profiles where lower(trim(nickname)) = lower(nick) and id <> uid) then
      raise exception 'That nickname is taken.';
    end if;
  end if;
  select * into cur from profiles where id = uid;
  if p_mode = 'nickname' and coalesce(nick, cur.nickname) is null then
    raise exception 'Pick a nickname first.';
  end if;
  if p_mode = 'name' and coalesce(nm, cur.trivia_name, cur.display_name) is null then
    raise exception 'Add your name first.';
  end if;
  begin
    insert into profiles (id, nickname, trivia_name, board_name, trivia_hidden)
    values (uid, nick, nm, case when p_mode = 'nickname' then 'nickname' else 'name' end, p_mode = 'hidden')
    on conflict (id) do update set
      nickname = coalesce(excluded.nickname, profiles.nickname),
      trivia_name = coalesce(excluded.trivia_name, profiles.trivia_name),
      board_name = case when p_mode = 'hidden' then profiles.board_name else excluded.board_name end,
      trivia_hidden = excluded.trivia_hidden;
  exception when unique_violation then
    raise exception 'That nickname is taken.';
  end;
  return my_board_name();
end $$;

-- Staff: remove someone's nickname (they go back to name + initial).
create or replace function admin_clear_nickname(p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  update profiles set nickname = null, board_name = 'name' where id = p_user;
end $$;

-- Board label: nickname if chosen, else "Ana R."; null if hidden or nothing to show.
create or replace function trivia_label(p_user uuid) returns text
language sql stable security definer set search_path = public as $$
  select case when p.trivia_hidden then null
              when p.board_name = 'nickname' and p.nickname is not null then trim(p.nickname)
              else nullif(trim(
                split_part(trim(coalesce(p.trivia_name, p.display_name, '')), ' ', 1) || ' ' ||
                coalesce(nullif(left(split_part(trim(coalesce(p.trivia_name, p.display_name, '')), ' ', 2), 1), '') || '.', '')
              ), '') end
    from profiles p where p.id = p_user;
$$;

-- Same as before; a chosen nickname also counts as having a board name.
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
      select 1 from profiles where id = uid and (trivia_hidden or coalesce(trivia_name, display_name) is not null
                                         or (board_name = 'nickname' and nickname is not null))),
    'theme', trivia_theme(wk),
    'upcoming', trivia_upcoming(wk),
    'champ', (select jsonb_build_object('week_of', w.week_of, 'city', trivia_city_name(p_venue))
                from trivia_winners(wk - 7, city) w where w.venue_id = p_venue));
end;
$$;

revoke execute on function nickname_available(text), my_board_name(), set_board_name(text, text, text), admin_clear_nickname(uuid) from public, anon;
grant execute on function nickname_available(text), my_board_name(), set_board_name(text, text, text), admin_clear_nickname(uuid) to authenticated;
grant execute on function trivia_status(text) to anon, authenticated;
