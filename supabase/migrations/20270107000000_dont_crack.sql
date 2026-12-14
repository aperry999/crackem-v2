-- Don't Crack: a live bluffing game night at one brewery (pilot build, Aubrey's brief of Dec 13).
-- A night is 3 rounds of 5 questions; each question runs write (players type a fake answer),
-- vote (pick the truth among the fakes), reveal. Breaks follow rounds 1 and 2.
--
-- The game clock is dc_nights.phase_ends_at. Phones and the TV page count down and call
-- dc_advance(night) at zero; dc_advance locks that one night row and makes at most one transition,
-- so any number of simultaneous calls move the night once. No cron, no Edge Functions.
-- Every function takes a night id and locks only that night: nights at different breweries never
-- wait on each other. A running night reads its own settings snapshot (dc_nights.settings).
--
-- Changes from the brief (see the PR):
--   * The truth and house lies are rows in dc_fakes (kind truth/house) with random uuid ids, so a
--     vote option never reveals which one is true. dc_votes.fake_id points at the chosen row.
--   * Points per player per question live in dc_points; dc_players.score is their sum, so hiding a
--     fake after scoring just re-scores that question.
--   * Round-3 prompts carry their own house lies, so player questions also reach 4 options.
--   * dc_r3_min_optins is used as the break-screen nudge target: until that many players have
--     answered a prompt, the break screen asks the others to answer one.
--   * Realtime uses realtime.send (Broadcast from Database) with a small state message per change;
--     phones then read dc_state. The TV page has no sign-in, so it polls dc_tv instead.
--   * mark_events_gone (nightly loader) now skips events with source 'crackem', or it would
--     remove game-night listings every night.

-- Clock. Tests can set dc.now; requests from the app (session user authenticator) never can.
create or replace function dc_now() returns timestamptz
language sql stable set search_path = public as $$
  select case when session_user <> 'authenticator' and nullif(current_setting('dc.now', true), '') is not null
              then current_setting('dc.now', true)::timestamptz else now() end;
$$;

-- Settings ------------------------------------------------------------------------------------
insert into app_config (key, value) values
  ('dc_write_secs', '45'), ('dc_vote_secs', '30'), ('dc_reveal_secs', '45'), ('dc_break_secs', '600'),
  ('dc_grace_secs', '3'), ('dc_submit_grace_secs', '2'),
  ('dc_mult_r1', '1'), ('dc_mult_r2', '2'), ('dc_mult_r3', '3'),
  ('dc_pts_truth', '1000'), ('dc_pts_fooled', '500'),
  ('dc_show_all_max', '8'), ('dc_vote_set_size', '6'), ('dc_min_options', '4'),
  ('dc_min_players', '3'), ('dc_cancel_after_mins', '30'), ('dc_lobby_open_mins', '60'),
  ('dc_r3_min_optins', '5'),
  -- Test values from the brief, not real pricing. Bills are recorded, never charged.
  ('dc_rate_cents', '500'), ('dc_free_under', '4'), ('dc_cap_cents', '3700')
on conflict (key) do nothing;

-- Venue, then market, then global: per-city values can be added later as
-- 'dc_write_secs:market:orlando' or 'dc_write_secs:venue:<id>' with no code change.
create or replace function dc_cfg(p_key text, p_venue text) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select value from app_config where key = p_key || ':venue:' || p_venue),
    (select value from app_config where key = p_key || ':market:' || (select market_id from venues where id = p_venue)),
    (select value from app_config where key = p_key))::numeric;
$$;

create or replace function dc_snapshot(p_venue text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_object_agg(k, dc_cfg(k, p_venue))
    from unnest(array['dc_write_secs','dc_vote_secs','dc_reveal_secs','dc_break_secs','dc_grace_secs',
      'dc_submit_grace_secs','dc_mult_r1','dc_mult_r2','dc_mult_r3','dc_pts_truth','dc_pts_fooled',
      'dc_show_all_max','dc_vote_set_size','dc_min_options','dc_min_players','dc_cancel_after_mins',
      'dc_lobby_open_mins','dc_r3_min_optins','dc_rate_cents','dc_free_under','dc_cap_cents']) k;
$$;

-- Tables --------------------------------------------------------------------------------------
create table if not exists dc_nights (
  id                  bigint generated always as identity primary key,
  venue_id            text not null references venues(id) on delete cascade,
  market_id           text not null references markets(id),
  starts_at           timestamptz not null,
  local_date          date not null,                       -- the venue's date at starts_at
  mode                text not null default 'family' check (mode in ('family', 'after_dark')),
  promo_text          text,
  room_code           text not null,
  status              text not null default 'scheduled'
                      check (status in ('scheduled', 'lobby', 'live', 'paused', 'finished', 'cancelled')),
  round_no            int not null default 0,
  q_no                int not null default 0,
  phase               text not null default 'lobby' check (phase in ('lobby', 'write', 'vote', 'reveal', 'break', 'final')),
  phase_ends_at       timestamptz,
  paused_remaining_ms int,
  current_nq_id       bigint,
  no_charge           boolean not null default false,
  event_id            text,
  settings            jsonb not null default '{}'::jsonb,  -- snapshot taken at start
  problem             text,                                -- shown to staff (e.g. out of questions)
  winner_user_id      uuid references auth.users(id) on delete set null,
  created_by          uuid references auth.users(id) on delete set null,
  created_at          timestamptz not null default now(),
  started_at          timestamptz,
  finished_at         timestamptz
);
create unique index if not exists dc_nights_room_code on dc_nights (room_code) where status not in ('finished', 'cancelled');
create index if not exists dc_nights_venue on dc_nights (venue_id, starts_at);
create index if not exists dc_nights_open on dc_nights (status) where status not in ('finished', 'cancelled');
create index if not exists dc_nights_market_day on dc_nights (market_id, local_date);

create table if not exists dc_questions (
  id           bigint generated always as identity primary key,
  kind         text not null check (kind in ('general', 'local', 'brewery')),
  venue_id     text references venues(id) on delete cascade,      -- brewery questions
  market_id    text references markets(id),                         -- local questions
  question     text not null,
  answer       text not null,
  house_lies   text[] not null default '{}',
  source_url   text,
  family_safe  boolean not null default true,
  status       text not null default 'draft' check (status in ('draft', 'approved', 'rejected', 'retired')),
  approved_at  timestamptz,
  created_by   uuid references auth.users(id) on delete set null,
  created_at   timestamptz not null default now(),
  check (kind <> 'brewery' or venue_id is not null),
  check (kind <> 'local' or market_id is not null)
);
create index if not exists dc_questions_pick on dc_questions (kind, status);

create table if not exists dc_seen (
  user_id      uuid not null references auth.users(id) on delete cascade,
  question_id  bigint not null references dc_questions(id) on delete cascade,
  seen_at      timestamptz not null default now(),
  primary key (user_id, question_id)
);
create index if not exists dc_seen_question on dc_seen (question_id);

create table if not exists dc_prompts (
  id          bigint generated always as identity primary key,
  prompt      text not null,               -- {name} = the player's first name
  house_lies  text[] not null default '{}',
  active      boolean not null default true,
  sort        int not null default 0
);

create table if not exists dc_players (
  night_id       bigint not null references dc_nights(id) on delete cascade,
  user_id        uuid not null references auth.users(id) on delete cascade,
  joined_at      timestamptz not null default now(),
  join_method    text not null check (join_method in ('geofence', 'room_code')),
  checkin_id     bigint,
  prompt_id      bigint references dc_prompts(id),
  prompt_answer  text,
  featured_order int,                      -- round 3 question number about this player
  is_admin       boolean not null default false,
  score          int not null default 0,
  fooled_total   int not null default 0,
  eligible       boolean,
  place          int,
  primary key (night_id, user_id)
);
create index if not exists dc_players_user on dc_players (user_id);

create table if not exists dc_night_questions (
  id               bigint generated always as identity primary key,
  night_id         bigint not null references dc_nights(id) on delete cascade,
  round_no         int not null,
  q_no             int not null,
  question_id      bigint references dc_questions(id) on delete set null,   -- null in round 3 player questions
  subject_user_id  uuid references auth.users(id) on delete set null,
  question_text    text not null,
  truth_text       text not null,
  house_lies       text[] not null default '{}',
  multiplier       int not null,
  opened_at        timestamptz not null,
  scored_at        timestamptz,
  unique (night_id, round_no, q_no)
);
create index if not exists dc_nq_question on dc_night_questions (question_id);

create table if not exists dc_fakes (
  id            uuid primary key default gen_random_uuid(),
  nq_id         bigint not null references dc_night_questions(id) on delete cascade,
  user_id       uuid references auth.users(id) on delete cascade,      -- null for truth and house lies
  kind          text not null default 'player' check (kind in ('player', 'house', 'truth')),
  text          text not null,
  norm_text     text not null,
  display_text  text not null,
  hidden        boolean not null default false,
  merged_into   uuid references dc_fakes(id) on delete set null,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  unique (nq_id, user_id)
);

create table if not exists dc_vote_sets (
  nq_id    bigint not null references dc_night_questions(id) on delete cascade,
  user_id  uuid not null references auth.users(id) on delete cascade,
  options  uuid[] not null,
  primary key (nq_id, user_id)
);

create table if not exists dc_votes (
  nq_id     bigint not null references dc_night_questions(id) on delete cascade,
  user_id   uuid not null references auth.users(id) on delete cascade,
  fake_id   uuid not null references dc_fakes(id) on delete cascade,
  voted_at  timestamptz not null default now(),
  primary key (nq_id, user_id)
);

create table if not exists dc_points (
  nq_id         bigint not null references dc_night_questions(id) on delete cascade,
  user_id       uuid not null references auth.users(id) on delete cascade,
  truth_pts     int not null default 0,
  fooled_count  int not null default 0,
  fooled_pts    int not null default 0,
  bonus_pts     int not null default 0,
  points        int not null default 0,
  primary key (nq_id, user_id)
);

create table if not exists dc_blocked_words (
  word  text not null,
  list  text not null check (list in ('always', 'family')),
  primary key (word, list)
);

create table if not exists dc_bills (
  night_id      bigint primary key references dc_nights(id) on delete cascade,
  player_count  int not null,
  rate_cents    int not null,
  free_under    int not null,
  cap_cents     int not null,
  no_charge     boolean not null,
  amount_cents  int not null,
  status        text not null default 'recorded',   -- not charged in the pilot
  created_at    timestamptz not null default now()
);

alter table dc_nights enable row level security;
alter table dc_questions enable row level security;
alter table dc_seen enable row level security;
alter table dc_prompts enable row level security;
alter table dc_players enable row level security;
alter table dc_night_questions enable row level security;
alter table dc_fakes enable row level security;
alter table dc_vote_sets enable row level security;
alter table dc_votes enable row level security;
alter table dc_points enable row level security;
alter table dc_blocked_words enable row level security;
alter table dc_bills enable row level security;
-- Players read their own nights directly; everything else (answers above all) only through functions.
create or replace function dc_in_night(p_night bigint) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from dc_players where night_id = p_night and user_id = auth.uid());
$$;
drop policy if exists "my nights" on dc_nights;
create policy "my nights" on dc_nights for select to authenticated using (dc_in_night(id));
drop policy if exists "my nights players" on dc_players;
create policy "my nights players" on dc_players for select to authenticated using (dc_in_night(night_id));

-- Who can run a night. Admins in the pilot; brewery staff for their own venue can be added here.
create or replace function dc_can_manage(p_venue text) returns boolean
language sql stable security definer set search_path = public as $$
  select is_admin();
$$;

-- Text helpers --------------------------------------------------------------------------------
-- "The Beatles!" -> "beatles": lowercase, punctuation to spaces, leading a/an/the dropped.
create or replace function dc_norm(p text) returns text
language sql immutable as $$
  select regexp_replace(
           trim(regexp_replace(regexp_replace(lower(coalesce(p, '')), '[^a-z0-9]+', ' ', 'g'), '\s+', ' ', 'g')),
           '^(a|an|the) ', '');
$$;

-- What every phone and the TV show: upper case and no trailing punctuation, so the real answer's
-- careful formatting can't give it away next to typed fakes.
create or replace function dc_display(p text) returns text
language sql immutable as $$
  select upper(regexp_replace(regexp_replace(trim(coalesce(p, '')), '\s+', ' ', 'g'), '[.!?,;:]+$', ''));
$$;

create or replace function dc_lev(a text, b text) returns int
language plpgsql immutable as $$
declare
  prev int[]; cur int[]; i int; j int; la int := length(a); lb int := length(b);
begin
  if la = 0 then return lb; end if;
  if lb = 0 then return la; end if;
  prev := array(select generate_series(0, lb));
  for i in 1..la loop
    cur := array[i];
    for j in 1..lb loop
      cur := cur || least(prev[j + 1] + 1, cur[j] + 1,
                          prev[j] + case when substr(a, i, 1) = substr(b, j, 1) then 0 else 1 end);
    end loop;
    prev := cur;
  end loop;
  return prev[lb + 1];
end $$;

-- True when a fake is the real answer or very close to it.
create or replace function dc_too_close(p_fake text, p_truth text) returns boolean
language plpgsql immutable as $$
declare
  f text := dc_norm(p_fake); t text := dc_norm(p_truth);
  fs text := replace(f, ' ', ''); ts text := replace(t, ' ', '');
begin
  if fs = '' or ts = '' then return false; end if;
  if fs = ts or regexp_replace(fs, 's$', '') = regexp_replace(ts, 's$', '') then return true; end if;
  if length(ts) >= 5 and dc_lev(fs, ts) <= (case when length(ts) >= 10 then 2 else 1 end) then return true; end if;
  return false;
end $$;

-- Blocked words: whole words (and simple plurals). 'always' every night, 'family' in Family mode.
create or replace function dc_blocked(p text, p_mode text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from dc_blocked_words w,
           regexp_split_to_table(lower(coalesce(p, '')), '[^a-z0-9]+') t(tok)
     where (w.list = 'always' or (w.list = 'family' and p_mode = 'family'))
       and tok <> '' and (tok = w.word or tok = w.word || 's' or tok = w.word || 'es'))
  or exists (  -- multi-word entries, matched on the normalized text
    select 1 from dc_blocked_words w
     where position(' ' in w.word) > 0
       and (w.list = 'always' or (w.list = 'family' and p_mode = 'family'))
       and (' ' || dc_norm(p) || ' ') like ('% ' || w.word || ' %'));
$$;

insert into dc_blocked_words (word, list) values
  ('nigger','always'),('nigga','always'),('faggot','always'),('fag','always'),('kike','always'),('spic','always'),
  ('chink','always'),('gook','always'),('wetback','always'),('tranny','always'),('retard','always'),('coon','always'),
  ('raghead','always'),('dyke','always'),
  ('fuck','family'),('fucking','family'),('shit','family'),('bitch','family'),('ass','family'),('asshole','family'),
  ('dick','family'),('cock','family'),('pussy','family'),('cunt','family'),('sex','family'),('porn','family'),
  ('boobs','family'),('tits','family'),('penis','family'),('vagina','family'),('whore','family'),('slut','family'),
  ('bastard','family'),('piss','family'),('damn','family'),('blowjob','family'),('dildo','family'),('horny','family')
on conflict do nothing;

-- Round-3 prompts ({name} = the player's first name). House lies keep 4 options with few players.
insert into dc_prompts (prompt, house_lies, sort)
select * from (values
  ('What was {name}''s first job?', array['Lifeguard','Paper route','Movie theater usher'], 10),
  ('What was the first concert {name} went to?', array['Garth Brooks','Backstreet Boys','Metallica'], 20),
  ('What did {name} want to be as a kid?', array['Astronaut','Veterinarian','Pro wrestler'], 30),
  ('What is {name}''s go-to karaoke song?', array['Don''t Stop Believin''','Sweet Caroline','Bohemian Rhapsody'], 40),
  ('What was {name}''s first car?', array['Honda Civic','Ford Taurus','Jeep Wrangler'], 50),
  ('What food can {name} not stand?', array['Olives','Mushrooms','Cilantro'], 60),
  ('What is the weirdest thing {name} has ever eaten?', array['Alligator','Frog legs','Crickets'], 70),
  ('What was {name}''s childhood pet''s name?', array['Biscuit','Sparky','Mr. Whiskers'], 80),
  ('What celebrity did {name} meet?', array['Shaquille O''Neal','Guy Fieri','Dolly Parton'], 90),
  ('What is {name}''s hidden talent?', array['Juggling','Whistling with fingers','Solving a Rubik''s Cube'], 100)
) v(prompt, house_lies, sort)
where not exists (select 1 from dc_prompts);

-- Name on phones and TV: the leaderboard name, or "Player N" for someone who hides theirs.
create or replace function dc_label(p_night bigint, p_user uuid) returns text
language sql stable security definer set search_path = public as $$
  select coalesce(trivia_label(p_user), 'Player ' || (
    select count(*) from dc_players p where p.night_id = p_night
       and p.joined_at <= (select joined_at from dc_players where night_id = p_night and user_id = p_user)));
$$;

create or replace function dc_first_name(p_user uuid) returns text
language sql stable security definer set search_path = public as $$
  select case when p.board_name = 'nickname' and p.nickname is not null and not p.trivia_hidden then trim(p.nickname)
              else coalesce(nullif(split_part(trim(coalesce(p.trivia_name, p.display_name, '')), ' ', 1), ''), 'this player') end
    from profiles p where p.id = p_user
  union all select 'this player' limit 1;
$$;

-- A night's setting: its snapshot once started, live config before that.
create or replace function dc_set(p_night dc_nights, p_key text) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce((p_night.settings->>p_key)::numeric, dc_cfg(p_key, p_night.venue_id));
$$;

-- Room code: 5 characters, no O/0 or I/1 (or L) look-alikes, unique among open nights.
create or replace function dc_new_room_code() returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  alphabet text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  code text;
begin
  loop
    code := (select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
               from generate_series(1, 5));
    exit when not exists (select 1 from dc_nights where room_code = code and status not in ('finished', 'cancelled'));
  end loop;
  return code;
end $$;

-- Realtime: one private channel per night. Phones get a small message on every change and then
-- read dc_state. A failure here must never stop the game.
create or replace function dc_notify(p_night bigint, p_event text, p_payload jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform realtime.send(p_payload || jsonb_build_object('night_id', p_night, 'server_now', now()),
                        p_event, 'dc_night:' || p_night, true);
exception when others then null;
end $$;

create or replace function dc_nights_broadcast() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (new.status, new.phase, new.round_no, new.q_no, new.phase_ends_at, new.current_nq_id)
     is distinct from (old.status, old.phase, old.round_no, old.q_no, old.phase_ends_at, old.current_nq_id) then
    perform dc_notify(new.id, 'state', jsonb_build_object('status', new.status, 'phase', new.phase,
      'round', new.round_no, 'q', new.q_no, 'ends_at', new.phase_ends_at));
  end if;
  return new;
end $$;
drop trigger if exists dc_nights_broadcast on dc_nights;
create trigger dc_nights_broadcast after update on dc_nights for each row execute function dc_nights_broadcast();

-- Only that night's players (and staff) may listen to its channel.
do $$ begin
  if to_regclass('realtime.messages') is not null then
    execute 'drop policy if exists "dc night members" on realtime.messages';
    execute $p$create policy "dc night members" on realtime.messages for select to authenticated
      using (realtime.topic() ~ '^dc_night:[0-9]+$'
             and (public.is_admin() or public.dc_in_night(split_part(realtime.topic(), ':', 2)::bigint)))$p$;
  end if;
end $$;

-- Engine --------------------------------------------------------------------------------------
-- Pick a pool question for a night: approved, right kind, family-safe in Family mode, not asked
-- tonight, not asked by another night in the same market on the same date (no texting answers
-- between breweries), and preferring questions none of the current players has seen. The advisory
-- lock covers only this market and date, so two nights opening at once can't take the same one.
create or replace function dc_pick_question(p_night dc_nights, p_kind text) returns dc_questions
language plpgsql volatile security definer set search_path = public as $$
declare q dc_questions;
begin
  perform pg_advisory_xact_lock(hashtextextended('dc_pick/' || p_night.market_id || '/' || p_night.local_date, 0));
  select x.* into q from dc_questions x
   where x.status = 'approved' and x.kind = p_kind
     and (p_kind <> 'brewery' or x.venue_id = p_night.venue_id)
     and (p_kind <> 'local' or x.market_id = p_night.market_id)
     and (p_night.mode <> 'family' or x.family_safe)
     and not exists (select 1 from dc_night_questions nq join dc_nights o on o.id = nq.night_id
                      where nq.question_id = x.id
                        and (o.id = p_night.id
                             or (o.market_id = p_night.market_id and o.local_date = p_night.local_date
                                 and o.status <> 'cancelled')))
   order by (select count(*) from dc_seen s join dc_players p on p.user_id = s.user_id
              where p.night_id = p_night.id and s.question_id = x.id), random()
   limit 1;
  return q;
end $$;

-- Open question p_q of round p_round. Returns false when the pool has nothing left (the night is
-- paused with a note for staff; resuming tries again).
create or replace function dc_open_question(p_night bigint, p_round int, p_q int) returns boolean
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  q dc_questions;
  pl dc_players;
  pr dc_prompts;
  nqid bigint;
  kinds text[];
  k text;
begin
  select * into n from dc_nights where id = p_night;
  if p_round = 3 then
    select * into pl from dc_players where night_id = p_night and featured_order = p_q;
  end if;
  if pl.user_id is not null then
    select * into pr from dc_prompts where id = pl.prompt_id;
    insert into dc_night_questions (night_id, round_no, q_no, subject_user_id, question_text, truth_text, house_lies, multiplier, opened_at)
    values (p_night, p_round, p_q, pl.user_id, replace(pr.prompt, '{name}', dc_first_name(pl.user_id)),
            pl.prompt_answer, pr.house_lies, dc_set(n, 'dc_mult_r3')::int, dc_now())
    returning id into nqid;
  else
    kinds := case when p_round = 2 and p_q <= 2 then array['brewery', 'general']
                  when p_round = 2 then array['local', 'general']
                  else array['general'] end;
    foreach k in array kinds loop
      q := dc_pick_question(n, k);
      exit when q.id is not null;
    end loop;
    if q.id is null then
      update dc_nights set status = 'paused', paused_remaining_ms = 0,
             problem = format('Out of questions for round %s question %s. Approve more questions, then resume.', p_round, p_q)
       where id = p_night;
      return false;
    end if;
    insert into dc_night_questions (night_id, round_no, q_no, question_id, question_text, truth_text, house_lies, multiplier, opened_at)
    values (p_night, p_round, p_q, q.id, q.question, q.answer, q.house_lies,
            dc_set(n, 'dc_mult_r' || p_round)::int, dc_now())
    returning id into nqid;
    insert into dc_seen (user_id, question_id)
    select user_id, q.id from dc_players where night_id = p_night on conflict do nothing;
  end if;
  update dc_nights set round_no = p_round, q_no = p_q, phase = 'write', current_nq_id = nqid, problem = null,
         phase_ends_at = dc_now() + ((dc_set(n, 'dc_write_secs')) * interval '1 second')
   where id = p_night;
  return true;
end $$;

-- Players who play a question: joined before it opened. The round-3 subject sits theirs out.
create or replace function dc_active(p_nq bigint) returns setof uuid
language sql stable security definer set search_path = public as $$
  select p.user_id from dc_players p join dc_night_questions nq on nq.night_id = p.night_id
   where nq.id = p_nq and p.joined_at <= nq.opened_at and p.user_id is distinct from nq.subject_user_id;
$$;

-- A fake's group: itself, or the fake it was merged into.
create or replace function dc_group(p_fake uuid) returns uuid
language sql stable security definer set search_path = public as $$
  select coalesce(merged_into, id) from dc_fakes where id = p_fake;
$$;

-- write -> vote: merge identical fakes, add the truth and enough house lies, build each voter's set.
create or replace function dc_build_votes(p_nq bigint) returns void
language plpgsql volatile security definer set search_path = public as $$
declare
  nq dc_night_questions;
  n dc_nights;
  voters uuid[];
  distinct_n int;
  need int;
  show_all int; set_size int; min_opts int;
  truth_id uuid;
  v uuid;
  own uuid;
  picks uuid[];
  lies uuid[];
  shown jsonb := '{}'::jsonb;
  lie text;
begin
  select * into nq from dc_night_questions where id = p_nq;
  select * into n from dc_nights where id = nq.night_id;
  show_all := dc_set(n, 'dc_show_all_max'); set_size := dc_set(n, 'dc_vote_set_size'); min_opts := dc_set(n, 'dc_min_options');

  -- Identical fakes: the earliest stays, the rest point at it (both authors get the credit).
  update dc_fakes f set merged_into = c.keep
    from (select id, first_value(id) over (partition by norm_text order by created_at, id) as keep
            from dc_fakes where nq_id = p_nq and kind = 'player' and not hidden) c
   where f.id = c.id and c.keep <> f.id;

  insert into dc_fakes (nq_id, kind, text, norm_text, display_text)
  values (p_nq, 'truth', nq.truth_text, dc_norm(nq.truth_text), dc_display(nq.truth_text))
  returning id into truth_id;

  voters := array(select dc_active(p_nq));
  select count(*) into distinct_n from dc_fakes where nq_id = p_nq and kind = 'player' and not hidden and merged_into is null;
  -- Someone who wrote sees every fake but their own: truth + (distinct - 1) + lies >= min options.
  need := greatest(0, min_opts - distinct_n);
  if coalesce(array_length(voters, 1), 0) > show_all then
    need := greatest(need, (set_size - 1) - greatest(distinct_n - 1, 0));
  end if;
  foreach lie in array coalesce(nq.house_lies, '{}') loop
    exit when need <= 0;
    continue when dc_norm(lie) = '' or dc_too_close(lie, nq.truth_text)
               or exists (select 1 from dc_fakes where nq_id = p_nq and norm_text = dc_norm(lie));
    insert into dc_fakes (nq_id, kind, text, norm_text, display_text)
    values (p_nq, 'house', lie, dc_norm(lie), dc_display(lie));
    need := need - 1;
  end loop;
  lies := array(select id from dc_fakes where nq_id = p_nq and kind = 'house');

  delete from dc_vote_sets where nq_id = p_nq;
  foreach v in array (select array(select u from unnest(voters) u order by random())) loop
    own := (select coalesce(merged_into, id) from dc_fakes where nq_id = p_nq and user_id = v and not hidden);
    if array_length(voters, 1) <= show_all then
      picks := array(select id from dc_fakes where nq_id = p_nq and kind = 'player' and not hidden
                        and merged_into is null and id is distinct from own) || lies;
    else
      -- Big rooms: the fakes shown least so far this question, random tie-break.
      picks := array(select id from dc_fakes where nq_id = p_nq and kind = 'player' and not hidden
                        and merged_into is null and id is distinct from own
                      order by coalesce((shown->>id::text)::int, 0), random() limit set_size - 1);
      if coalesce(array_length(picks, 1), 0) < set_size - 1 then
        picks := picks || lies[1:(set_size - 1 - coalesce(array_length(picks, 1), 0))];
      end if;
      select shown || coalesce(jsonb_object_agg(x::text, coalesce((shown->>x::text)::int, 0) + 1), '{}')
        into shown from unnest(picks) x;
    end if;
    insert into dc_vote_sets (nq_id, user_id, options)
    values (p_nq, v, array(select o from unnest(picks || truth_id) o order by random()));
  end loop;

  update dc_nights set phase = 'vote', phase_ends_at = dc_now() + ((dc_set(n, 'dc_vote_secs')) * interval '1 second')
   where id = n.id;
end $$;

-- Player totals are the sum of their question points.
create or replace function dc_retotal(p_night bigint) returns void
language sql volatile security definer set search_path = public as $$
  update dc_players p set score = coalesce(t.pts, 0), fooled_total = coalesce(t.fooled, 0)
    from dc_players p2
    left join (select x.user_id, sum(x.points)::int pts, sum(x.fooled_count)::int fooled
                 from dc_points x join dc_night_questions nq on nq.id = x.nq_id
                where nq.night_id = p_night group by x.user_id) t on t.user_id = p2.user_id
   where p.night_id = p_night and p2.night_id = p.night_id and p2.user_id = p.user_id;
$$;

-- Score one question (again, if a fake is hidden later). Votes for hidden fakes count for nothing.
create or replace function dc_score(p_nq bigint) returns void
language plpgsql volatile security definer set search_path = public as $$
declare
  nq dc_night_questions;
  n dc_nights;
  pts_truth int; pts_fooled int;
begin
  select * into nq from dc_night_questions where id = p_nq;
  select * into n from dc_nights where id = nq.night_id;
  pts_truth := dc_set(n, 'dc_pts_truth'); pts_fooled := dc_set(n, 'dc_pts_fooled');
  delete from dc_points where nq_id = p_nq;

  with votes as (
    select vt.user_id as voter, f.kind, coalesce(f.merged_into, f.id) as grp
      from dc_votes vt join dc_fakes f on f.id = vt.fake_id
     where vt.nq_id = p_nq and not f.hidden
  ), players as (select u as user_id from dc_active(p_nq) u)
  insert into dc_points (nq_id, user_id, truth_pts, fooled_count, fooled_pts, points)
  select p_nq, p.user_id,
         tp.truth_pts, coalesce(fc.n, 0), coalesce(fc.n, 0) * pts_fooled * nq.multiplier,
         tp.truth_pts + coalesce(fc.n, 0) * pts_fooled * nq.multiplier
    from players p
    cross join lateral (select case when exists (select 1 from votes where voter = p.user_id and kind = 'truth')
                                    then pts_truth * nq.multiplier else 0 end as truth_pts) tp
    left join lateral (
      select count(*)::int n from votes v
       where v.kind = 'player' and v.voter <> p.user_id
         and v.grp = (select coalesce(merged_into, id) from dc_fakes
                       where nq_id = p_nq and user_id = p.user_id and not hidden)) fc on true;

  -- Round 3: the subject earns the average of what everyone else earned on their question.
  if nq.subject_user_id is not null then
    insert into dc_points (nq_id, user_id, bonus_pts, points)
    select p_nq, nq.subject_user_id, coalesce(round(avg(points)), 0)::int, coalesce(round(avg(points)), 0)::int
      from dc_points where nq_id = p_nq
    on conflict (nq_id, user_id) do update set bonus_pts = excluded.bonus_pts, points = excluded.points;
  end if;

  update dc_night_questions set scored_at = dc_now() where id = p_nq;
  perform dc_retotal(nq.night_id);
end $$;

-- End of night: eligibility, places, badges, title, bill.
create or replace function dc_finish(p_night bigint) returns void
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  cnt int;
  r record;
begin
  select * into n from dc_nights where id = p_night;
  -- Eligible: a confirmed check-in here on the night's local date, or confirmed from 6 hours
  -- before the start to the end (a night that runs past midnight). Staff never place.
  update dc_players p set
    is_admin = exists (select 1 from admins a where a.user_id = p.user_id),
    eligible = not exists (select 1 from admins a where a.user_id = p.user_id)
               and (checked_in_today(p.user_id, n.venue_id, n.starts_at)
                    or exists (select 1 from checkins c where c.user_id = p.user_id and c.venue_id = n.venue_id
                                 and c.status = 'confirmed'
                                 and c.confirmed_at between n.starts_at - interval '6 hours' and greatest(dc_now(), now()))),
    place = null
   where p.night_id = p_night;
  update dc_players p set place = rk.pl
    from (select user_id, row_number() over (order by score desc, fooled_total desc, joined_at, user_id) pl
            from dc_players where night_id = p_night and eligible) rk
   where p.night_id = p_night and p.user_id = rk.user_id;
  update dc_nights set winner_user_id = (select user_id from dc_players where night_id = p_night and place = 1)
   where id = p_night;
  for r in select user_id from dc_players where night_id = p_night and place <= 3 loop
    perform award_badges(r.user_id);
  end loop;

  -- Bill: non-staff players who wrote at least one fake. Settings come from the night's snapshot.
  select count(distinct f.user_id) into cnt
    from dc_fakes f join dc_night_questions nq on nq.id = f.nq_id
    join dc_players p on p.night_id = nq.night_id and p.user_id = f.user_id
   where nq.night_id = p_night and f.kind = 'player' and not p.is_admin;
  insert into dc_bills (night_id, player_count, rate_cents, free_under, cap_cents, no_charge, amount_cents)
  values (p_night, cnt, dc_set(n, 'dc_rate_cents'), dc_set(n, 'dc_free_under'), dc_set(n, 'dc_cap_cents'), n.no_charge,
          case when n.no_charge or cnt < dc_set(n, 'dc_free_under') then 0
               else least(cnt * dc_set(n, 'dc_rate_cents'), dc_set(n, 'dc_cap_cents')) end)
  on conflict (night_id) do nothing;

  update dc_nights set status = 'finished', phase = 'final', phase_ends_at = null, finished_at = dc_now()
   where id = p_night;
end $$;

-- Round 3: up to 5 players who answered a prompt, in random order.
create or replace function dc_pick_featured(p_night bigint) returns void
language sql volatile security definer set search_path = public as $$
  update dc_players p set featured_order = f.n
    from (select user_id, row_number() over (order by random()) n from dc_players
           where night_id = p_night and prompt_id is not null and nullif(trim(prompt_answer), '') is not null) f
   where p.night_id = p_night and p.user_id = f.user_id and f.n <= 5;
$$;

-- The one place the night moves forward. Safe to call any time, from any number of phones.
create or replace function dc_advance(p_night bigint) returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  cnt int;
begin
  select * into n from dc_nights where id = p_night for update;
  if not found or n.status in ('finished', 'cancelled', 'paused') then return coalesce(n.status, 'missing'); end if;
  if n.phase_ends_at is null or dc_now() < n.phase_ends_at then return 'not_yet'; end if;

  if n.status = 'scheduled' then
    update dc_nights set status = 'lobby', phase = 'lobby', phase_ends_at = starts_at where id = p_night;
    return 'lobby';
  end if;

  if n.status = 'lobby' then
    select count(*) into cnt from dc_players where night_id = p_night;
    if cnt >= dc_set(n, 'dc_min_players') then
      update dc_nights set status = 'live', started_at = dc_now(), settings = dc_snapshot(venue_id) where id = p_night;
      perform dc_open_question(p_night, 1, 1);
      return 'started';
    elsif dc_now() >= n.starts_at + ((dc_set(n, 'dc_cancel_after_mins')) * interval '1 minute') then
      update dc_nights set status = 'cancelled', phase_ends_at = null,
             problem = 'Cancelled: fewer than ' || dc_set(n, 'dc_min_players') || ' players joined.' where id = p_night;
      update events set gone_at = now() where id = n.event_id;
      return 'cancelled';
    else
      -- Wait for players; check again shortly (and the moment someone joins).
      update dc_nights set phase_ends_at = least(dc_now() + interval '30 seconds',
             n.starts_at + ((dc_set(n, 'dc_cancel_after_mins')) * interval '1 minute')) where id = p_night;
      return 'waiting';
    end if;
  end if;

  -- live
  if n.phase = 'write' then
    perform dc_build_votes(n.current_nq_id);
    return 'vote';
  elsif n.phase = 'vote' then
    perform dc_score(n.current_nq_id);
    update dc_nights set phase = 'reveal', phase_ends_at = dc_now() + ((dc_set(n, 'dc_reveal_secs')) * interval '1 second')
     where id = p_night;
    return 'reveal';
  elsif n.phase = 'reveal' then
    if n.q_no < 5 then
      perform dc_open_question(p_night, n.round_no, n.q_no + 1);
      return 'write';
    elsif n.round_no < 3 then
      update dc_nights set phase = 'break', phase_ends_at = dc_now() + ((dc_set(n, 'dc_break_secs')) * interval '1 second')
       where id = p_night;
      return 'break';
    else
      perform dc_finish(p_night);
      return 'final';
    end if;
  elsif n.phase = 'break' then
    if n.round_no + 1 = 3 then perform dc_pick_featured(p_night); end if;
    perform dc_open_question(p_night, n.round_no + 1, 1);
    return 'write';
  end if;
  return 'noop';
end $$;

-- Player functions ----------------------------------------------------------------------------
-- Test breweries' nights are seen only by their owner and staff.
create or replace function dc_visible(p_night dc_nights) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select v.test_owner is null or v.test_owner = auth.uid() from venues v where v.id = p_night.venue_id), false)
         or is_admin();
$$;

-- Lobby opens dc_lobby_open_mins before the start; move a scheduled night into it if due.
create or replace function dc_touch(p_night bigint) returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  if exists (select 1 from dc_nights where id = p_night and status in ('scheduled', 'lobby', 'live')
               and phase_ends_at is not null and phase_ends_at <= dc_now()) then
    perform dc_advance(p_night);
  end if;
end $$;

-- Join with location (at the brewery) or the room code on the TV. Either way, a phone that is at the
-- brewery starts its check-in here (the 15-minute dwell), so a room-code joiner can still place.
drop function if exists dc_join(bigint, double precision, double precision, text);
create or replace function dc_join(p_night bigint, p_lat double precision, p_lon double precision, p_room_code text,
                                   p_mocked boolean default false)
returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  n dc_nights;
  here boolean;
  method text;
  ci jsonb;
  cid bigint;
begin
  if uid is null then return jsonb_build_object('ok', false, 'reason', 'signed_out'); end if;
  perform dc_touch(p_night);
  select * into n from dc_nights where id = p_night;
  if not found or not dc_visible(n) then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if exists (select 1 from dc_players where night_id = p_night and user_id = uid) then
    return jsonb_build_object('ok', true, 'already', true);
  end if;
  if n.status not in ('lobby', 'live', 'paused') then
    return jsonb_build_object('ok', false, 'reason', case when n.status = 'scheduled' then 'not_open' else 'over' end,
                              'opens_at', n.starts_at - ((dc_set(n, 'dc_lobby_open_mins')) * interval '1 minute'));
  end if;
  if exists (select 1 from dc_players p join dc_nights o on o.id = p.night_id
              where p.user_id = uid and o.id <> p_night and o.status in ('lobby', 'live', 'paused')) then
    return jsonb_build_object('ok', false, 'reason', 'in_other_night');
  end if;
  here := coalesce(trivia_here(n.venue_id, p_lat, p_lon), false);
  if here then method := 'geofence';
  elsif upper(trim(coalesce(p_room_code, ''))) = n.room_code then method := 'room_code';
  else return jsonb_build_object('ok', false, 'reason', case when nullif(trim(coalesce(p_room_code, '')), '') is null
                                                          then 'too_far' else 'bad_code' end);
  end if;

  -- Start a check-in here if they have none today (needs the phone at the brewery).
  if here and not checked_in_today(uid, n.venue_id)
     and not exists (select 1 from checkins where user_id = uid and venue_id = n.venue_id and status = 'pending'
                       and created_at > now() - interval '3 hours') then
    begin
      ci := check_in(n.venue_id, p_lat, p_lon, coalesce(p_mocked, false));
      cid := (ci->>'checkin_id')::bigint;
    exception when others then ci := null;
    end;
  end if;
  if cid is null then
    select id into cid from checkins where user_id = uid and venue_id = n.venue_id
       and (status = 'pending' or checked_in_today(uid, n.venue_id)) order by created_at desc limit 1;
  end if;

  insert into dc_players (night_id, user_id, joined_at, join_method, checkin_id, is_admin)
  values (p_night, uid, dc_now(), method, cid, exists (select 1 from admins where user_id = uid))
  on conflict do nothing;
  -- Past the start time and now enough players: start at the next tick.
  if n.status = 'lobby' and dc_now() >= n.starts_at then
    update dc_nights set phase_ends_at = least(phase_ends_at, dc_now()) where id = p_night;
  end if;
  perform dc_notify(p_night, 'players', jsonb_build_object('count', (select count(*) from dc_players where night_id = p_night)));
  return jsonb_build_object('ok', true, 'method', method, 'checkin', ci);
end $$;

create or replace function dc_set_prompt(p_night bigint, p_prompt bigint, p_answer text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  a text := trim(regexp_replace(coalesce(p_answer, ''), '\s+', ' ', 'g'));
begin
  select * into n from dc_nights where id = p_night;
  if not exists (select 1 from dc_players where night_id = p_night and user_id = auth.uid()) then
    return jsonb_build_object('ok', false, 'reason', 'not_joined');
  end if;
  if n.round_no >= 3 or n.status in ('finished', 'cancelled') then return jsonb_build_object('ok', false, 'reason', 'too_late'); end if;
  if p_prompt is null then
    update dc_players set prompt_id = null, prompt_answer = null where night_id = p_night and user_id = auth.uid();
    return jsonb_build_object('ok', true);
  end if;
  if not exists (select 1 from dc_prompts where id = p_prompt and active) then return jsonb_build_object('ok', false, 'reason', 'bad_prompt'); end if;
  if length(a) < 1 then return jsonb_build_object('ok', false, 'reason', 'empty'); end if;
  if length(a) > 60 then return jsonb_build_object('ok', false, 'reason', 'too_long'); end if;
  if dc_blocked(a, n.mode) then return jsonb_build_object('ok', false, 'reason', 'blocked'); end if;
  update dc_players set prompt_id = p_prompt, prompt_answer = a where night_id = p_night and user_id = auth.uid();
  return jsonb_build_object('ok', true);
end $$;

-- Every writer in, or every voter in: end the phase after a short grace.
create or replace function dc_maybe_end_early(p_nq bigint) returns void
language plpgsql volatile security definer set search_path = public as $$
declare
  nq dc_night_questions; n dc_nights; need int; got int;
begin
  select * into nq from dc_night_questions where id = p_nq;
  select * into n from dc_nights where id = nq.night_id;
  if n.status <> 'live' or n.current_nq_id <> p_nq then return; end if;
  if n.phase = 'write' then
    select count(*) into need from dc_active(p_nq);
    select count(*) into got from dc_fakes f where f.nq_id = p_nq and f.kind = 'player' and f.user_id in (select dc_active(p_nq));
  elsif n.phase = 'vote' then
    select count(*) into need from dc_vote_sets where nq_id = p_nq;
    select count(*) into got from dc_votes where nq_id = p_nq;
  else return;
  end if;
  perform dc_notify(n.id, 'progress', jsonb_build_object('phase', n.phase, 'done', got, 'of', need));
  if need > 0 and got >= need then
    update dc_nights set phase_ends_at = least(phase_ends_at, dc_now() + ((dc_set(n, 'dc_grace_secs')) * interval '1 second'))
     where id = n.id and phase = n.phase and current_nq_id = p_nq;
  end if;
end $$;

create or replace function dc_submit_fake(p_nq bigint, p_text text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  nq dc_night_questions;
  n dc_nights;
  t text := trim(regexp_replace(coalesce(p_text, ''), '\s+', ' ', 'g'));
begin
  select * into nq from dc_night_questions where id = p_nq;
  select * into n from dc_nights where id = nq.night_id;
  if not found then return jsonb_build_object('ok', false, 'reason', 'closed'); end if;
  if n.current_nq_id is distinct from p_nq or n.phase <> 'write'
     or (n.status = 'live' and dc_now() > n.phase_ends_at + ((dc_set(n, 'dc_submit_grace_secs')) * interval '1 second'))
     or n.status not in ('live', 'paused') then
    return jsonb_build_object('ok', false, 'reason', 'closed');
  end if;
  if uid = nq.subject_user_id then return jsonb_build_object('ok', false, 'reason', 'about_you'); end if;
  if not exists (select 1 from dc_active(p_nq) u where u = uid) then
    return jsonb_build_object('ok', false, 'reason', 'next_question');
  end if;
  if dc_norm(t) = '' then return jsonb_build_object('ok', false, 'reason', 'empty'); end if;
  if length(t) > 60 then return jsonb_build_object('ok', false, 'reason', 'too_long'); end if;
  if dc_too_close(t, nq.truth_text) then return jsonb_build_object('ok', false, 'reason', 'too_close'); end if;
  if dc_blocked(t, n.mode) then return jsonb_build_object('ok', false, 'reason', 'blocked'); end if;
  insert into dc_fakes (nq_id, user_id, kind, text, norm_text, display_text)
  values (p_nq, uid, 'player', t, dc_norm(t), dc_display(t))
  on conflict (nq_id, user_id) do update set text = excluded.text, norm_text = excluded.norm_text,
    display_text = excluded.display_text, updated_at = now(), hidden = false;
  perform dc_maybe_end_early(p_nq);
  return jsonb_build_object('ok', true, 'text', dc_display(t));
end $$;

create or replace function dc_vote(p_nq bigint, p_option uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  nq dc_night_questions;
  n dc_nights;
begin
  select * into nq from dc_night_questions where id = p_nq;
  select * into n from dc_nights where id = nq.night_id;
  if not found or n.current_nq_id is distinct from p_nq or n.phase <> 'vote' or n.status not in ('live', 'paused')
     or (n.status = 'live' and dc_now() > n.phase_ends_at + ((dc_set(n, 'dc_submit_grace_secs')) * interval '1 second')) then
    return jsonb_build_object('ok', false, 'reason', 'closed');
  end if;
  if not exists (select 1 from dc_vote_sets s join dc_fakes f on f.id = p_option
                  where s.nq_id = p_nq and s.user_id = uid and p_option = any (s.options) and not f.hidden) then
    return jsonb_build_object('ok', false, 'reason', 'not_an_option');
  end if;
  insert into dc_votes (nq_id, user_id, fake_id) values (p_nq, uid, p_option)
  on conflict (nq_id, user_id) do update set fake_id = excluded.fake_id, voted_at = now();
  perform dc_maybe_end_early(p_nq);
  return jsonb_build_object('ok', true);
end $$;

-- The reveal: every option that was on a screen, fakes first (least convincing first), then the
-- truth, with who wrote each and who fell for it.
create or replace function dc_reveal(p_nq bigint) returns jsonb
language sql stable security definer set search_path = public as $$
  with nq as (select * from dc_night_questions where id = p_nq),
  opts as (
    select f.* from dc_fakes f where f.nq_id = p_nq and not f.hidden and f.merged_into is null
       and (f.kind = 'truth' or exists (select 1 from dc_vote_sets s where s.nq_id = p_nq and f.id = any (s.options)))
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', o.id, 'text', o.display_text, 'kind', o.kind,
      'authors', (select coalesce(jsonb_agg(dc_label(nq.night_id, a.user_id) order by a.created_at), '[]')
                    from dc_fakes a where a.kind = 'player' and not a.hidden and coalesce(a.merged_into, a.id) = o.id),
      'fooled', (select coalesce(jsonb_agg(dc_label(nq.night_id, v.user_id) order by v.voted_at), '[]')
                   from dc_votes v where v.nq_id = p_nq and v.fake_id = o.id))
    order by (o.kind = 'truth'), (select count(*) from dc_votes v where v.nq_id = p_nq and v.fake_id = o.id), o.created_at), '[]')
  from opts o, nq;
$$;

create or replace function dc_leaderboard(p_night bigint, p_limit int default 100) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by (x->>'rank')::int), '[]') from (
    select jsonb_build_object('rank', row_number() over (order by score desc, fooled_total desc, joined_at, user_id),
             'name', dc_label(p_night, user_id), 'score', score, 'place', place, 'me', user_id = auth.uid()) x
      from dc_players where night_id = p_night
     order by score desc, fooled_total desc, joined_at, user_id limit p_limit) t;
$$;

-- Everything the current screen needs, for the person asking. Moves the night along if it's due.
create or replace function dc_state(p_night bigint) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  n dc_nights;
  me dc_players;
  nq dc_night_questions;
  v venues;
  active boolean;
  res jsonb;
begin
  perform dc_touch(p_night);
  select * into n from dc_nights where id = p_night;
  if not found or not dc_visible(n) then return null; end if;
  select * into v from venues where id = n.venue_id;
  select * into me from dc_players where night_id = p_night and user_id = uid;
  select * into nq from dc_night_questions where id = n.current_nq_id;
  active := me.user_id is not null and nq.id is not null and me.joined_at <= nq.opened_at
            and uid is distinct from nq.subject_user_id;

  res := jsonb_build_object(
    'night_id', n.id, 'venue_id', n.venue_id, 'venue', v.name, 'starts_at', n.starts_at, 'mode', n.mode,
    'status', n.status, 'phase', n.phase, 'round', n.round_no, 'q', n.q_no,
    'ends_at', n.phase_ends_at, 'paused_remaining_ms', n.paused_remaining_ms, 'server_now', dc_now(),
    'room_code', case when me.user_id is not null or dc_can_manage(n.venue_id) then n.room_code end,
    'players', (select count(*) from dc_players where night_id = p_night),
    'joined', me.user_id is not null,
    'staff', dc_can_manage(n.venue_id),
    'tv_url', 'https://crackem-support.pages.dev/dc/?code=' || n.room_code,
    -- Their check-in here, so the game screen can confirm it once the dwell time is up.
    'checkin', (select jsonb_build_object('id', c.id, 'status', c.status,
                  'ready_at', c.dwell_from + dwell_minutes() * interval '1 minute')
                  from checkins c where me.user_id is not null and c.user_id = uid and c.venue_id = n.venue_id
                   and ((c.status = 'pending' and c.created_at > now() - interval '3 hours')
                        or (c.status = 'confirmed' and c.confirmed_at > n.starts_at - interval '6 hours'))
                 order by (c.status = 'confirmed') desc, c.created_at desc limit 1),
    'me', case when me.user_id is not null then jsonb_build_object(
            'score', me.score, 'place', me.place, 'eligible', me.eligible, 'name', dc_label(p_night, uid),
            'prompt_id', me.prompt_id, 'prompt_answer', me.prompt_answer, 'active', active,
            'subject', nq.subject_user_id is not null and uid = nq.subject_user_id) end);

  if n.phase in ('write', 'vote', 'reveal') and nq.id is not null then
    res := res || jsonb_build_object('question', jsonb_build_object(
      'id', nq.id, 'text', nq.question_text, 'multiplier', nq.multiplier,
      'about', case when nq.subject_user_id is not null then dc_first_name(nq.subject_user_id) end));
  end if;
  if n.phase = 'write' and nq.id is not null then
    res := res || jsonb_build_object(
      'my_fake', (select display_text from dc_fakes where nq_id = nq.id and user_id = uid),
      'done', (select count(*) from dc_fakes f where f.nq_id = nq.id and f.kind = 'player'),
      'of', (select count(*) from dc_active(nq.id)));
  elsif n.phase = 'vote' and nq.id is not null then
    res := res || jsonb_build_object(
      'options', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'text', f.display_text) order by o.ord), '[]')
                    from dc_vote_sets s, unnest(s.options) with ordinality o(id, ord) join dc_fakes f on f.id = o.id
                   where s.nq_id = nq.id and s.user_id = uid and not f.hidden),
      'my_vote', (select fake_id from dc_votes where nq_id = nq.id and user_id = uid),
      'done', (select count(*) from dc_votes where nq_id = nq.id),
      'of', (select count(*) from dc_vote_sets where nq_id = nq.id));
  elsif n.phase = 'reveal' and nq.id is not null then
    res := res || jsonb_build_object(
      'reveal', dc_reveal(nq.id),
      'my_points', (select points from dc_points where nq_id = nq.id and user_id = uid),
      'my_vote', (select fake_id from dc_votes where nq_id = nq.id and user_id = uid));
  end if;
  if n.phase in ('break', 'final', 'reveal') or n.status in ('lobby', 'scheduled') then
    res := res || jsonb_build_object('leaderboard', dc_leaderboard(p_night, 10));
  end if;
  if n.phase in ('lobby', 'break') or n.status in ('lobby', 'scheduled') then
    res := res || jsonb_build_object('promo', n.promo_text,
      'optins', (select count(*) from dc_players where night_id = p_night and prompt_id is not null),
      'optin_goal', dc_set(n, 'dc_r3_min_optins'),
      'prompts', case when n.round_no < 3 then (select coalesce(jsonb_agg(jsonb_build_object('id', pr.id, 'text', replace(replace(replace(pr.prompt, '{name}''s', 'your'), '{name} has', 'you have'), '{name}', 'you')) order by pr.sort, pr.id), '[]')
                                                 from dc_prompts pr where pr.active) end);
  end if;
  if n.status = 'finished' then
    res := res || jsonb_build_object(
      'winner', dc_label(p_night, n.winner_user_id),
      'title', case when n.winner_user_id is not null then 'Best Liar at ' || v.name end,
      'top', (select coalesce(jsonb_agg(jsonb_build_object('place', place, 'name', dc_label(p_night, user_id), 'score', score) order by place), '[]')
                from dc_players where night_id = p_night and place <= 3),
      'best_lie', (select jsonb_build_object('text', f.display_text, 'fooled', x.n)
                     from dc_fakes f join lateral (select count(*) n from dc_votes vt where vt.fake_id = coalesce(f.merged_into, f.id)) x on true
                     join dc_night_questions q2 on q2.id = f.nq_id
                    where q2.night_id = p_night and f.user_id = uid and f.kind = 'player' and not f.hidden and x.n > 0
                    order by x.n desc, f.created_at limit 1),
      'badge_earned', me.place <= 3);
  end if;
  return res;
end $$;

-- TV page: public, by room code, never shows a fake before the reveal.
create or replace function dc_tv(p_code text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  v venues;
  nq dc_night_questions;
  res jsonb;
begin
  select * into n from dc_nights where room_code = upper(trim(p_code))
   order by (status in ('finished', 'cancelled')), starts_at desc limit 1;
  if not found then return null; end if;
  perform dc_touch(n.id);
  select * into n from dc_nights where id = n.id;
  select * into v from venues where id = n.venue_id;
  select * into nq from dc_night_questions where id = n.current_nq_id;
  res := jsonb_build_object('night_id', n.id, 'venue', v.name, 'room_code', n.room_code, 'starts_at', n.starts_at,
    'status', n.status, 'phase', n.phase, 'round', n.round_no, 'q', n.q_no, 'ends_at', n.phase_ends_at,
    'paused_remaining_ms', n.paused_remaining_ms, 'server_now', dc_now(), 'promo', n.promo_text,
    'players', (select count(*) from dc_players where night_id = n.id));
  if n.status in ('scheduled', 'lobby') then
    res := res || jsonb_build_object('names', (select coalesce(jsonb_agg(dc_label(n.id, user_id) order by joined_at), '[]')
                                                 from dc_players where night_id = n.id));
  end if;
  if n.phase in ('write', 'vote', 'reveal') and nq.id is not null then
    res := res || jsonb_build_object('question', nq.question_text, 'multiplier', nq.multiplier,
      'about', case when nq.subject_user_id is not null then dc_first_name(nq.subject_user_id) end,
      'done', case n.phase when 'write' then (select count(*) from dc_fakes where nq_id = nq.id and kind = 'player')
                           when 'vote' then (select count(*) from dc_votes where nq_id = nq.id) end,
      'of', case n.phase when 'write' then (select count(*) from dc_active(nq.id))
                         when 'vote' then (select count(*) from dc_vote_sets where nq_id = nq.id) end);
  end if;
  if n.phase = 'reveal' and nq.id is not null then res := res || jsonb_build_object('reveal', dc_reveal(nq.id)); end if;
  if n.phase in ('break', 'final') then res := res || jsonb_build_object('leaderboard', dc_leaderboard(n.id, 10)); end if;
  if n.status = 'finished' then
    res := res || jsonb_build_object('top', (select coalesce(jsonb_agg(jsonb_build_object('place', place, 'name', dc_label(n.id, user_id), 'score', score) order by place), '[]')
                                               from dc_players where night_id = n.id and place <= 3),
                                     'title', case when n.winner_user_id is not null then 'Best Liar at ' || v.name end);
  end if;
  return res;
end $$;

-- Venue page card: tonight's and upcoming nights here.
create or replace function dc_venue_nights(p_venue text) returns jsonb
language sql volatile security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', n.id, 'starts_at', n.starts_at, 'status', n.status, 'mode', n.mode,
           'joined', exists (select 1 from dc_players p where p.night_id = n.id and p.user_id = auth.uid()),
           'players', (select count(*) from dc_players p where p.night_id = n.id))
         order by n.starts_at), '[]')
    from dc_nights n
   where n.venue_id = p_venue and dc_visible(n)
     and (n.status in ('lobby', 'live', 'paused')
          or (n.status = 'scheduled' and n.starts_at < now() + interval '14 days')
          or (n.status = 'finished' and n.finished_at > now() - interval '3 hours'));
$$;

-- The night this person is in right now (to reopen the game screen).
create or replace function dc_my_night() returns bigint
language sql stable security definer set search_path = public as $$
  select p.night_id from dc_players p join dc_nights n on n.id = p.night_id
   where p.user_id = auth.uid() and n.status in ('lobby', 'live', 'paused') order by p.joined_at desc limit 1;
$$;

-- Staff functions -----------------------------------------------------------------------------
-- Schedule one night at each venue, all at the same local wall-clock time in each venue's zone.
-- Creates the event listing (not for test breweries) and a room code.
create or replace function dc_schedule_night(p_venues text[], p_local_start timestamp, p_mode text,
                                             p_promo text, p_no_charge boolean) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  vid text;
  v venues;
  st timestamptz;
  nid bigint;
  ids bigint[] := '{}';
begin
  foreach vid in array p_venues loop
    if not dc_can_manage(vid) then raise exception 'not allowed'; end if;
    select * into v from venues where id = vid;
    if not found then raise exception 'unknown venue %', vid; end if;
    st := p_local_start at time zone venue_tz(vid);
    insert into dc_nights (venue_id, market_id, starts_at, local_date, mode, promo_text, room_code, no_charge,
                           status, phase, phase_ends_at, created_by)
    values (vid, v.market_id, st, venue_local_date(vid, st), coalesce(p_mode, 'family'), nullif(trim(coalesce(p_promo, '')), ''),
            dc_new_room_code(), coalesce(p_no_charge, false), 'scheduled', 'lobby',
            st - ((dc_cfg('dc_lobby_open_mins', vid)) * interval '1 minute'), auth.uid())
    returning id into nid;
    if v.test_owner is null then
      insert into events (id, venue_id, market_id, title, category, event_date, starts_at, ends_at, source)
      values ('dc-' || nid, vid, v.market_id, 'Don''t Crack game night', 'games', venue_local_date(vid, st), st,
              st + interval '1 hour', 'crackem')
      on conflict (id) do nothing;
      update dc_nights set event_id = 'dc-' || nid where id = nid;
    end if;
    ids := ids || nid;
  end loop;
  return jsonb_build_object('ok', true, 'ids', to_jsonb(ids));
end $$;

create or replace function dc_cancel_night(p_night bigint) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare n dc_nights;
begin
  select * into n from dc_nights where id = p_night for update;
  if not found or not dc_can_manage(n.venue_id) then raise exception 'not allowed'; end if;
  if n.status in ('finished', 'cancelled') then return jsonb_build_object('ok', false, 'reason', n.status); end if;
  update dc_nights set status = 'cancelled', phase_ends_at = null, problem = 'Cancelled by staff.' where id = p_night;
  update events set gone_at = now() where id = n.event_id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function dc_start_now(p_night bigint) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare n dc_nights; r text;
begin
  select * into n from dc_nights where id = p_night for update;
  if not found or not dc_can_manage(n.venue_id) then raise exception 'not allowed'; end if;
  if n.status not in ('scheduled', 'lobby') then return jsonb_build_object('ok', false, 'reason', n.status); end if;
  if (select count(*) from dc_players where night_id = p_night) < dc_set(n, 'dc_min_players') then
    if n.status = 'scheduled' then
      update dc_nights set status = 'lobby', phase = 'lobby', phase_ends_at = starts_at where id = p_night;
    end if;
    return jsonb_build_object('ok', false, 'reason', 'not_enough_players', 'need', dc_set(n, 'dc_min_players'));
  end if;
  update dc_nights set status = 'lobby', phase = 'lobby', starts_at = least(starts_at, dc_now()), phase_ends_at = dc_now()
   where id = p_night;
  r := dc_advance(p_night);
  return jsonb_build_object('ok', r = 'started', 'result', r);
end $$;

create or replace function dc_pause(p_night bigint) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare n dc_nights;
begin
  select * into n from dc_nights where id = p_night for update;
  if not found or not dc_can_manage(n.venue_id) then raise exception 'not allowed'; end if;
  if n.status <> 'live' then return jsonb_build_object('ok', false, 'reason', n.status); end if;
  update dc_nights set status = 'paused',
         paused_remaining_ms = greatest(0, floor(extract(epoch from (phase_ends_at - dc_now())) * 1000))::int
   where id = p_night;
  return jsonb_build_object('ok', true);
end $$;

create or replace function dc_resume(p_night bigint) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare n dc_nights;
begin
  select * into n from dc_nights where id = p_night for update;
  if not found or not dc_can_manage(n.venue_id) then raise exception 'not allowed'; end if;
  if n.status <> 'paused' then return jsonb_build_object('ok', false, 'reason', n.status); end if;
  update dc_nights set status = 'live', problem = null,
         phase_ends_at = dc_now() + ((coalesce(paused_remaining_ms, 0) / 1000.0) * interval '1 second'),
         paused_remaining_ms = null
   where id = p_night;
  return jsonb_build_object('ok', true);
end $$;

-- Take a fake off every phone and the TV. Votes for it are dropped; if it was already scored, the
-- question is scored again without it.
create or replace function dc_hide_fake(p_fake uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare f dc_fakes; nq dc_night_questions; n dc_nights; grp uuid;
begin
  select * into f from dc_fakes where id = p_fake;
  select * into nq from dc_night_questions where id = f.nq_id;
  select * into n from dc_nights where id = nq.night_id for update;
  if not found or not dc_can_manage(n.venue_id) then raise exception 'not allowed'; end if;
  if f.kind = 'truth' then return jsonb_build_object('ok', false, 'reason', 'truth'); end if;
  grp := coalesce(f.merged_into, f.id);
  update dc_fakes set hidden = true where id = grp or merged_into = grp;
  delete from dc_votes where nq_id = nq.id and fake_id = grp;
  if nq.scored_at is not null then perform dc_score(nq.id); end if;
  perform dc_notify(n.id, 'state', jsonb_build_object('status', n.status, 'phase', n.phase, 'hidden', grp));
  return jsonb_build_object('ok', true);
end $$;

-- Live board across cities.
create or replace function dc_admin_nights(p_market text default null, p_status text default null) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare r record;
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  for r in select id from dc_nights where status in ('scheduled', 'lobby', 'live') and phase_ends_at <= dc_now() loop
    perform dc_advance(r.id);
  end loop;
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'id', n.id, 'venue', v.name, 'venue_id', n.venue_id, 'market_id', n.market_id, 'market', m.name,
      'starts_at', n.starts_at, 'tz', venue_tz(n.venue_id), 'status', n.status, 'phase', n.phase,
      'round', n.round_no, 'q', n.q_no, 'ends_at', n.phase_ends_at, 'room_code', n.room_code, 'mode', n.mode,
      'problem', n.problem, 'no_charge', n.no_charge,
      'players', (select count(*) from dc_players p where p.night_id = n.id),
      'bill_cents', (select amount_cents from dc_bills b where b.night_id = n.id))
    order by (n.status in ('finished', 'cancelled')), n.starts_at), '[]')
    from dc_nights n join venues v on v.id = n.venue_id join markets m on m.id = n.market_id
   where (p_market is null or n.market_id = p_market) and (p_status is null or n.status = p_status)
     and (n.status not in ('finished', 'cancelled') or n.starts_at > now() - interval '60 days'));
end $$;

-- One night in detail: players and the current question's fakes (so staff can hide one).
create or replace function dc_admin_night(p_night bigint) returns jsonb
language sql volatile security definer set search_path = public as $$
  select case when dc_can_manage(n.venue_id) then jsonb_build_object(
    'night', to_jsonb(n) - 'settings', 'venue', (select name from venues where id = n.venue_id),
    'tv_url', 'https://crackem-support.pages.dev/dc/?code=' || n.room_code,
    'players', (select coalesce(jsonb_agg(jsonb_build_object('name', dc_label(n.id, p.user_id), 'score', p.score,
                  'fooled', p.fooled_total, 'joined_at', p.joined_at, 'method', p.join_method, 'staff', p.is_admin,
                  'eligible', p.eligible, 'place', p.place, 'opted_in', p.prompt_id is not null,
                  'checked_in', checked_in_today(p.user_id, n.venue_id, n.starts_at) or checked_in_today(p.user_id, n.venue_id))
                  order by p.score desc, p.joined_at), '[]') from dc_players p where p.night_id = n.id),
    'question', (select jsonb_build_object('text', q.question_text, 'truth', q.truth_text, 'round', q.round_no, 'q', q.q_no)
                   from dc_night_questions q where q.id = n.current_nq_id),
    'fakes', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'text', f.display_text, 'kind', f.kind,
                'by', case when f.user_id is not null then dc_label(n.id, f.user_id) end, 'hidden', f.hidden,
                'merged', f.merged_into is not null) order by f.created_at), '[]')
                from dc_fakes f where f.nq_id = n.current_nq_id),
    'bill', (select to_jsonb(b) from dc_bills b where b.night_id = n.id)) end
  from dc_nights n where n.id = p_night;
$$;

-- Question pool.
create or replace function dc_admin_questions(p_status text default null, p_kind text default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  return jsonb_build_object(
    'questions', (select coalesce(jsonb_agg(to_jsonb(q) || jsonb_build_object(
                    'venue', (select name from venues where id = q.venue_id),
                    'used', (select count(*) from dc_night_questions nq where nq.question_id = q.id)) order by q.id desc), '[]')
                    from dc_questions q where (p_status is null or q.status = p_status) and (p_kind is null or q.kind = p_kind)),
    'counts', (select coalesce(jsonb_agg(c), '[]') from (
                 select jsonb_build_object('kind', kind, 'venue', (select name from venues where id = venue_id),
                          'market', market_id, 'approved', count(*) filter (where status = 'approved'),
                          'draft', count(*) filter (where status = 'draft')) c
                   from dc_questions group by kind, venue_id, market_id order by kind, market_id) t));
end $$;

-- Add or edit one question (id null = new). p: {id,kind,venue_id,market_id,question,answer,house_lies[],source_url,family_safe,status}
create or replace function dc_admin_save_question(p jsonb) returns bigint
language plpgsql volatile security definer set search_path = public as $$
declare qid bigint := (p->>'id')::bigint; st text := coalesce(p->>'status', 'draft');
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if qid is null then
    insert into dc_questions (kind, venue_id, market_id, question, answer, house_lies, source_url, family_safe, status, approved_at, created_by)
    values (coalesce(p->>'kind', 'general'), nullif(p->>'venue_id', ''), nullif(p->>'market_id', ''), trim(p->>'question'), trim(p->>'answer'),
            coalesce(array(select trim(x) from jsonb_array_elements_text(p->'house_lies') x where trim(x) <> ''), '{}'),
            nullif(trim(coalesce(p->>'source_url', '')), ''), coalesce((p->>'family_safe')::boolean, true), st,
            case when st = 'approved' then now() end, auth.uid())
    returning id into qid;
  else
    update dc_questions set kind = coalesce(p->>'kind', kind), venue_id = nullif(p->>'venue_id', ''), market_id = nullif(p->>'market_id', ''),
           question = coalesce(trim(p->>'question'), question), answer = coalesce(trim(p->>'answer'), answer),
           house_lies = coalesce(array(select trim(x) from jsonb_array_elements_text(p->'house_lies') x where trim(x) <> ''), house_lies),
           source_url = nullif(trim(coalesce(p->>'source_url', '')), ''), family_safe = coalesce((p->>'family_safe')::boolean, family_safe),
           status = st, approved_at = case when st = 'approved' then coalesce(approved_at, now()) else approved_at end
     where id = qid;
  end if;
  return qid;
end $$;

-- CSV import from the admin screen (rows already parsed by the app): same keys as save.
create or replace function dc_admin_import_questions(p_rows jsonb) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare r jsonb; n int := 0; bad jsonb := '[]';
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  for r in select * from jsonb_array_elements(p_rows) loop
    begin
      perform dc_admin_save_question(r - 'id');
      n := n + 1;
    exception when others then bad := bad || jsonb_build_object('question', r->>'question', 'error', sqlerrm);
    end;
  end loop;
  return jsonb_build_object('imported', n, 'failed', bad);
end $$;

create or replace function dc_admin_set_question_status(p_id bigint, p_status text) returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  update dc_questions set status = p_status, approved_at = case when p_status = 'approved' then coalesce(approved_at, now()) else approved_at end
   where id = p_id;
end $$;

-- Prompts, blocked words and settings.
create or replace function dc_admin_lists() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  return jsonb_build_object(
    'prompts', (select coalesce(jsonb_agg(to_jsonb(p) order by sort, id), '[]') from dc_prompts p),
    'words', (select coalesce(jsonb_agg(to_jsonb(w) order by list, word), '[]') from dc_blocked_words w),
    'settings', (select coalesce(jsonb_agg(jsonb_build_object('key', key, 'value', value) order by key), '[]')
                   from app_config where key like 'dc\_%'));
end $$;

create or replace function dc_admin_save_prompt(p_id bigint, p_prompt text, p_lies text[], p_active boolean) returns bigint
language plpgsql volatile security definer set search_path = public as $$
declare pid bigint := p_id;
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if pid is null then
    insert into dc_prompts (prompt, house_lies, active, sort) values (trim(p_prompt), coalesce(p_lies, '{}'), coalesce(p_active, true),
      coalesce((select max(sort) from dc_prompts), 0) + 10) returning id into pid;
  else
    update dc_prompts set prompt = coalesce(trim(p_prompt), prompt), house_lies = coalesce(p_lies, house_lies), active = coalesce(p_active, active)
     where id = pid;
  end if;
  return pid;
end $$;

create or replace function dc_admin_set_word(p_word text, p_list text, p_on boolean) returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if p_on then insert into dc_blocked_words (word, list) values (lower(trim(p_word)), p_list) on conflict do nothing;
  else delete from dc_blocked_words where word = lower(trim(p_word)) and list = p_list; end if;
end $$;

-- Only dc_ keys, and only numbers. A running night keeps its snapshot.
create or replace function dc_admin_set_setting(p_key text, p_value text) returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if p_key !~ '^dc_[a-z0-9_]+(:(venue|market):[A-Za-z0-9_.-]+)?$' then raise exception 'not a Don''t Crack setting'; end if;
  if p_value !~ '^[0-9]+(\.[0-9]+)?$' then raise exception 'must be a number'; end if;
  insert into app_config (key, value) values (p_key, p_value) on conflict (key) do update set value = excluded.value;
end $$;

-- Badge: top-3 finishes at Don't Crack nights (not at test breweries). Same counts as before plus one key.
insert into flags (key, enabled, note) values ('dont_crack', false, 'Don''t Crack badge on the badges page')
on conflict (key) do nothing;
insert into flag_users (key, user_id) select 'dont_crack', user_id from admins on conflict do nothing;
insert into badges (key, name, blurb, unit, levels, flag, sort, active) values
  ('straightface', 'Straight Face', 'Finish in the top 3 at a Don''t Crack game night.', 'top-3 finishes', '{1,5,15}', 'dont_crack', 100, true)
on conflict (key) do nothing;

create or replace function badge_counts(p_uid uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  with mine as (
    select distinct c.venue_id, v.market_id, coalesce(v.state, m.state) as state
      from checkins c join venues v on v.id = c.venue_id join markets m on m.id = v.market_id
     where c.user_id = p_uid and c.status = 'confirmed' and v.test_owner is null
  )
  select jsonb_build_object(
    -- Added a brewery, still active 7+ days later.
    'scout', (select count(*) from venues
               where added_by = p_uid and status = 'active' and test_owner is null
                 and created_at < now() - interval '7 days'),
    -- Updates that went live: applied, or a dogs/kids answer someone later agreed with.
    -- One per brewery per kind per 30 days, so repeat taps earn nothing.
    'fact', (select count(distinct (r.venue_id, r.kind, floor(extract(epoch from r.created_at) / 2592000)))
               from venue_reports r join venues v on v.id = r.venue_id
              where r.user_id = p_uid and v.test_owner is null
                and r.kind in ('hours_right', 'dogs', 'kids')
                and (r.outcome = 'applied'
                     or (r.kind in ('dogs', 'kids') and exists (
                           select 1 from venue_reports a where a.venue_id = r.venue_id and a.kind = r.kind
                              and a.value = r.value and a.outcome = 'applied')))),
    -- A closure report 30+ days old, never reopened, and the brewery is still not active.
    'heads', (select count(distinct r.venue_id) from venue_reports r join venues v on v.id = r.venue_id
               where r.user_id = p_uid and r.kind = 'closed' and r.reopened_at is null
                 and r.created_at < now() - interval '30 days'
                 and v.status <> 'active' and v.test_owner is null),
    -- Answered the after-check-in question (not "not sure", not the hours flag).
    'insider', (select count(distinct a.venue_id) from attribute_reports a join venues v on v.id = a.venue_id
                 where a.user_id = p_uid and a.value <> 'not_sure' and a.attribute not like 'hours%'
                   and v.test_owner is null),
    'explorer', (select count(*) from mine),
    -- Our real cities only (not the time-zone buckets or the test market), and a city with breweries.
    'city', (select count(*) from markets k
              where k.id not like 'us-%' and k.id <> 'test'
                and exists (select 1 from venues v where v.market_id = k.id and v.status = 'active' and v.test_owner is null)
                and not exists (select 1 from venues v where v.market_id = k.id and v.status = 'active'
                                   and v.test_owner is null
                                   and v.id not in (select venue_id from mine))),
    'road', (select count(distinct state) from mine where state is not null),
    'original', (select count(*) from profiles where id = p_uid and bubble_id is not null),
    'spin', (select count(distinct s.venue_id) from spin_results s join venues v on v.id = s.venue_id
              where s.user_id = p_uid and v.test_owner is null),
    'straightface', (select count(*) from dc_players p join dc_nights n on n.id = p.night_id join venues v on v.id = n.venue_id
                      where p.user_id = p_uid and p.place between 1 and 3 and n.status = 'finished' and v.test_owner is null)
  );
$$;
revoke execute on function badge_counts(uuid) from public, anon, authenticated;

-- The nightly loader marks events it didn't load as gone; game nights aren't from the loader.
create or replace function mark_events_gone(p_market text, p_from date, p_keep text[]) returns int
language sql security definer set search_path = public as $$
  with u as (
    update events set gone_at = now()
     where market_id = p_market and event_date >= p_from and gone_at is null
       and not (id = any(p_keep)) and coalesce(source, '') <> 'crackem'
    returning 1)
  select count(*)::int from u;
$$;
revoke execute on function mark_events_gone(text, date, text[]) from public, anon, authenticated;

-- Grants --------------------------------------------------------------------------------------
do $$
declare f text;
begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace s on s.oid = p.pronamespace
            where s.nspname = 'public' and p.proname like 'dc\_%' loop
    execute 'revoke all on function ' || f || ' from public, anon, authenticated';
  end loop;
end $$;
grant execute on function dc_join(bigint, double precision, double precision, text, boolean), dc_set_prompt(bigint, bigint, text),
  dc_submit_fake(bigint, text), dc_vote(bigint, uuid), dc_state(bigint), dc_venue_nights(text), dc_my_night(),
  dc_schedule_night(text[], timestamp, text, text, boolean), dc_cancel_night(bigint), dc_start_now(bigint),
  dc_pause(bigint), dc_resume(bigint), dc_hide_fake(uuid), dc_admin_nights(text, text), dc_admin_night(bigint),
  dc_admin_questions(text, text), dc_admin_save_question(jsonb), dc_admin_import_questions(jsonb),
  dc_admin_set_question_status(bigint, text), dc_admin_lists(), dc_admin_save_prompt(bigint, text, text[], boolean),
  dc_admin_set_word(text, text, boolean), dc_admin_set_setting(text, text), dc_in_night(bigint), dc_now()
  to authenticated;
-- The TV page has no sign-in: it reads by room code and keeps the clock moving.
grant execute on function dc_tv(text), dc_advance(bigint), dc_now(), dc_venue_nights(text) to anon, authenticated;
