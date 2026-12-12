-- Crack It (Aubrey's build spec, Dec 12): a daily five-letter word puzzle unlocked by a verified
-- check-in. One puzzle for everyone, midnight to midnight Pacific. The answer never leaves the
-- server until the game ends. Behind flag crack_it (off; Aubrey + testers via flag_users).
insert into flags (key, enabled, note) values ('crack_it', false, 'Crack It daily word puzzle')
on conflict (key) do nothing;
insert into flag_users (key, user_id)
select 'crack_it', a.user_id from admins a on conflict do nothing;
-- Hint: 'all' (everyone), 'plus' (Plus members only) or 'off'. Default pending Aubrey's decision.
insert into app_config (key, value) values ('crackit_hint', 'all') on conflict (key) do nothing;

create table if not exists crackit_puzzles (
  play_day date primary key,
  puzzle_no int not null unique,
  answer text not null check (answer ~ '^[a-z]{5}$'),
  theme text,
  loaded_at timestamptz not null default now()
);
alter table crackit_puzzles enable row level security;          -- no policies: no direct reads
revoke all on crackit_puzzles from anon, authenticated;

create table if not exists crackit_words (word text primary key check (word ~ '^[a-z]{5}$'));
alter table crackit_words enable row level security;
drop policy if exists crackit_words_read on crackit_words;
create policy crackit_words_read on crackit_words for select to authenticated using (true);

create table if not exists crackit_plays (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  play_day date not null references crackit_puzzles(play_day),
  venue_id text not null references venues(id),
  checkin_id bigint references checkins(id) on delete set null,
  guesses text[] not null default '{}',
  marks text[] not null default '{}',
  solved boolean not null default false,
  finished_at timestamptz,
  started_at timestamptz not null default now(),
  hint_pos smallint check (hint_pos between 1 and 5),
  unique (user_id, play_day)
);
create index if not exists crackit_plays_venue on crackit_plays (venue_id, play_day);
alter table crackit_plays enable row level security;
drop policy if exists crackit_plays_own on crackit_plays;
create policy crackit_plays_own on crackit_plays for select to authenticated using (user_id = auth.uid());

create or replace function crackit_day(p_at timestamptz default now()) returns date
language sql stable as $$ select (p_at at time zone 'America/Los_Angeles')::date $$;

-- The verified (confirmed) check-in at this venue on today's Pacific play day, newest first.
create or replace function crackit_checkin(p_user uuid, p_venue text) returns bigint
language sql stable security definer set search_path = public as $$
  select c.id from checkins c
   where c.user_id = p_user and c.venue_id = p_venue and c.status = 'confirmed'
     and crackit_day(coalesce(c.confirmed_at, c.created_at)) = crackit_day()
   order by c.confirmed_at desc nulls last limit 1;
$$;

-- Standard scoring: hits first, then near only while unmatched copies remain. H hit, N near, M miss.
create or replace function crackit_score(p_answer text, p_guess text) returns text
language plpgsql immutable as $$
declare res text[] := array['M','M','M','M','M']; pool jsonb := '{}'; c text; i int;
begin
  for i in 1..5 loop
    c := substr(p_answer, i, 1);
    if substr(p_guess, i, 1) = c then res[i] := 'H';
    else pool := jsonb_set(pool, array[c], to_jsonb(coalesce((pool->>c)::int, 0) + 1)); end if;
  end loop;
  for i in 1..5 loop
    c := substr(p_guess, i, 1);
    if res[i] <> 'H' and coalesce((pool->>c)::int, 0) > 0 then
      res[i] := 'N'; pool := jsonb_set(pool, array[c], to_jsonb((pool->>c)::int - 1));
    end if;
  end loop;
  return array_to_string(res, '');
end $$;

-- Streak by visit: consecutive solved plays (by play_day) back from the latest finished one.
create or replace function crackit_streak(p_user uuid) returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int from crackit_plays p
   where p.user_id = p_user and p.finished_at is not null and p.solved
     and p.play_day > coalesce((select max(play_day) from crackit_plays m
                                 where m.user_id = p_user and m.finished_at is not null and not m.solved), '-infinity'::date);
$$;

create or replace function crackit_hint_mode() returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select value from app_config where key = 'crackit_hint'), 'all');
$$;

-- Card + resume state. Never returns the answer while the game is unfinished.
create or replace function crackit_status(p_venue text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare uid uuid := auth.uid(); pz crackit_puzzles; pl crackit_plays; mode text := crackit_hint_mode();
begin
  if not flag_on('crack_it') then return null; end if;
  select * into pz from crackit_puzzles where play_day = crackit_day();
  if uid is not null then select * into pl from crackit_plays where user_id = uid and play_day = crackit_day(); end if;
  return jsonb_build_object(
    'has_puzzle', pz.play_day is not null,
    'puzzle_no', pz.puzzle_no, 'theme', pz.theme,
    'unlocked', uid is not null and crackit_checkin(uid, p_venue) is not null,
    'played', pl.id is not null,
    'played_venue', (select name from venues where id = pl.venue_id),
    'played_here', pl.venue_id = p_venue,
    'guesses', coalesce(to_jsonb(pl.guesses), '[]'), 'marks', coalesce(to_jsonb(pl.marks), '[]'),
    'solved', coalesce(pl.solved, false), 'finished', pl.finished_at is not null,
    'answer', case when pl.finished_at is not null then pz.answer end,
    'hint_pos', pl.hint_pos,
    'hint_letter', case when pl.hint_pos is not null then substr(pz.answer, pl.hint_pos, 1) end,
    'hint_available', mode = 'all' or (mode = 'plus' and uid is not null and is_plus(uid)),
    'streak', case when uid is not null then crackit_streak(uid) else 0 end,
    'games', case when uid is not null then (select count(*) from crackit_plays where user_id = uid) else 0 end,
    'resets_at', ((crackit_day() + 1)::timestamp at time zone 'America/Los_Angeles'));
end $$;

create or replace function crackit_start(p_venue text, p_lat double precision, p_lon double precision,
                                         p_mocked boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); v venues; ci bigint; pid bigint; d date := crackit_day();
begin
  if uid is null then return jsonb_build_object('ok', false, 'reason', 'signed_out'); end if;
  if not flag_on('crack_it') then return jsonb_build_object('ok', false, 'reason', 'off'); end if;
  if not exists (select 1 from crackit_puzzles where play_day = d) then return jsonb_build_object('ok', false, 'reason', 'no_puzzle'); end if;
  if p_mocked then return jsonb_build_object('ok', false, 'reason', 'mock_location'); end if;
  if exists (select 1 from crackit_plays where user_id = uid and play_day = d) then
    return jsonb_build_object('ok', true, 'resumed', true);           -- one play per day, any taproom
  end if;
  select * into v from venues where id = p_venue;
  ci := crackit_checkin(uid, p_venue);
  if ci is null then return jsonb_build_object('ok', false, 'reason', 'not_checked_in'); end if;
  if v.location is null or p_lat is null or p_lon is null
     or st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) > 150 then
    return jsonb_build_object('ok', false, 'reason', 'too_far');
  end if;
  insert into crackit_plays (user_id, play_day, venue_id, checkin_id) values (uid, d, p_venue, ci)
  on conflict (user_id, play_day) do nothing returning id into pid;
  return jsonb_build_object('ok', true, 'resumed', pid is null);
end $$;

create or replace function crackit_guess(p_word text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); w text := lower(trim(coalesce(p_word, ''))); pl crackit_plays; ans text; m text; won boolean;
begin
  if uid is null or not flag_on('crack_it') then return jsonb_build_object('ok', false, 'reason', 'off'); end if;
  select * into pl from crackit_plays where user_id = uid and play_day = crackit_day() for update;
  if pl.id is null then return jsonb_build_object('ok', false, 'reason', 'not_started'); end if;
  if pl.finished_at is not null then return jsonb_build_object('ok', false, 'reason', 'finished'); end if;
  if w !~ '^[a-z]{5}$' then return jsonb_build_object('ok', false, 'reason', 'five_letters'); end if;
  if not exists (select 1 from crackit_words where word = w) then return jsonb_build_object('ok', false, 'reason', 'not_a_word'); end if;
  select answer into ans from crackit_puzzles where play_day = pl.play_day;
  m := crackit_score(ans, w);
  won := m = 'HHHHH';
  update crackit_plays set guesses = guesses || w, marks = marks || m, solved = won,
         finished_at = case when won or cardinality(guesses) + 1 >= 6 then now() end
   where id = pl.id returning * into pl;
  return jsonb_build_object('ok', true, 'mark', m, 'n', cardinality(pl.guesses), 'solved', won,
    'finished', pl.finished_at is not null,
    'answer', case when pl.finished_at is not null then ans end,
    'streak', case when pl.finished_at is not null then crackit_streak(uid) end);
end $$;

-- One hint per puzzle, after the first guess: one answer letter in its spot not already hit.
create or replace function crackit_hint() returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); pl crackit_plays; ans text; mode text := crackit_hint_mode(); pos int;
begin
  if uid is null or not flag_on('crack_it') then return jsonb_build_object('ok', false, 'reason', 'off'); end if;
  if mode = 'off' or (mode = 'plus' and not is_plus(uid)) then return jsonb_build_object('ok', false, 'reason', 'not_available'); end if;
  select * into pl from crackit_plays where user_id = uid and play_day = crackit_day() for update;
  if pl.id is null or pl.finished_at is not null then return jsonb_build_object('ok', false, 'reason', 'not_playing'); end if;
  if cardinality(pl.guesses) = 0 then return jsonb_build_object('ok', false, 'reason', 'guess_first'); end if;
  select answer into ans from crackit_puzzles where play_day = pl.play_day;
  if pl.hint_pos is not null then
    return jsonb_build_object('ok', true, 'pos', pl.hint_pos, 'letter', substr(ans, pl.hint_pos, 1));
  end if;
  select i into pos from generate_series(1, 5) i
   where not exists (select 1 from unnest(pl.marks) mk where substr(mk, i, 1) = 'H')
   order by random() limit 1;
  if pos is null then return jsonb_build_object('ok', false, 'reason', 'nothing_left'); end if;
  update crackit_plays set hint_pos = pos where id = pl.id;
  return jsonb_build_object('ok', true, 'pos', pos, 'letter', substr(ans, pos, 1));
end $$;

-- Bulk load answers (staff, or the loader with the service key). Rows: play_day, puzzle_no?, answer, theme?
-- Answers are added to the word list. puzzle_no defaults to days since the first puzzle + 1.
create or replace function crackit_load_puzzles(p_rows jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare x jsonb; n int := 0; a text; first date;
begin
  if not (is_admin() or coalesce(coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb->>'role' = 'service_role', false)) then
    raise exception 'not allowed';
  end if;
  select least(coalesce(min(play_day), 'infinity'), (select min((y->>'play_day')::date) from jsonb_array_elements(p_rows) y))
    into first from crackit_puzzles;
  for x in select * from jsonb_array_elements(p_rows) loop
    a := lower(trim(x->>'answer'));
    insert into crackit_puzzles (play_day, puzzle_no, answer, theme)
    values ((x->>'play_day')::date, coalesce((x->>'puzzle_no')::int, (x->>'play_day')::date - first + 1), a,
            nullif(trim(coalesce(x->>'theme', '')), ''))
    on conflict (play_day) do update set answer = excluded.answer, theme = excluded.theme,
      puzzle_no = excluded.puzzle_no, loaded_at = now();
    insert into crackit_words (word) values (a) on conflict do nothing;
    n := n + 1;
  end loop;
  return jsonb_build_object('loaded', n);
end $$;

-- Word list loader (service key or staff), 1000s of rows per call.
create or replace function crackit_load_words(p_words text[]) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not (is_admin() or coalesce(coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb->>'role' = 'service_role', false)) then
    raise exception 'not allowed';
  end if;
  insert into crackit_words (word) select distinct lower(w) from unnest(p_words) w where lower(w) ~ '^[a-z]{5}$'
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $$;

-- Brewery monthly report: plays and unique players per venue per month.
create or replace function crackit_venue_month(p_venue text, p_month date) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('plays', count(*), 'players', count(distinct user_id))
    from crackit_plays where venue_id = p_venue and date_trunc('month', play_day) = date_trunc('month', p_month);
$$;

revoke all on function crackit_load_puzzles(jsonb), crackit_load_words(text[]), crackit_checkin(uuid, text),
  crackit_streak(uuid), crackit_venue_month(text, date) from public, anon, authenticated;
grant execute on function crackit_status(text), crackit_start(text, double precision, double precision, boolean),
  crackit_guess(text), crackit_hint() to authenticated;
grant execute on function crackit_load_puzzles(jsonb), crackit_load_words(text[]) to authenticated;  -- checks is_admin inside
