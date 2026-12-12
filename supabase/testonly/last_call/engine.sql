-- Last Call drawing engine. TEST ONLY (see README.md). Self-contained: no link to the live
-- venues, users or check-ins tables.
create extension if not exists pgcrypto;
drop schema if exists lastcall cascade;
create schema lastcall;
set search_path = lastcall, public;

-- Fake breweries and people. In a real build these would be venues and app users / mail entrants.
create table breweries (id text primary key, name text not null, tz text not null default 'America/New_York');
create table people (
  id bigint generated always as identity primary key,
  name text not null, email text, dob date not null,
  excluded boolean not null default false          -- staff / household (self-declared, checked at prize time)
);

-- One brewery-month. Settings lock once the month starts.
create table programs (
  id bigint generated always as identity primary key,
  brewery_id text not null references breweries(id),
  month date not null check (extract(day from month) = 1),
  stay_minutes int not null default 15 check (stay_minutes between 5 and 60),
  cap int not null default 3 check (cap between 1 and 5),
  finale_option text not null default 'last_day' check (finale_option in ('last_day', 'first_next')),
  finale_time time not null default '19:00',
  prize text not null, prize_value numeric(10,2) not null,
  knockout_seconds int not null default 25 check (knockout_seconds between 20 and 30),
  unique (brewery_id, month)
);

create table entries (
  id bigint generated always as identity primary key,
  program_id bigint not null references programs(id),
  person_id bigint not null references people(id),
  entry_day date not null,
  method text not null check (method in ('app', 'mail')),
  created_at timestamptz not null default now(),
  unique (program_id, person_id, entry_day)          -- one per person per brewery per day, both methods
);

-- Commit-then-reveal: seed_hash is recorded before the draw; seed is published with the result.
create table draws (
  id bigint generated always as identity primary key,
  program_id bigint not null references programs(id),
  entry_day date not null,
  seed_hash text not null, seed text,
  committed_at timestamptz not null default now(), drawn_at timestamptz,
  eligible int, winner_entry_id bigint references entries(id),
  no_winner boolean not null default false,
  unique (program_id, entry_day)
);

create table tickets (            -- finale tickets, one per daily win
  id bigint generated always as identity primary key,
  program_id bigint not null references programs(id),
  person_id bigint not null references people(id),
  draw_id bigint not null unique references draws(id)
);

create table finales (
  program_id bigint primary key references programs(id),
  seed_hash text not null, seed text,
  committed_at timestamptz not null default now(),
  starts_at timestamptz, knockout_order bigint[]      -- ticket ids, first out first; last = winner
);

-- Entry day: 4:00 a.m. to 4:00 a.m. brewery local time.
create function entry_day(p_tz text, p_at timestamptz) returns date
language sql immutable as $$ select ((p_at at time zone p_tz) - interval '4 hours')::date $$;

-- The month's key dates. last_day: entries through the second-to-last day, drawn the last morning,
-- finale that evening. first_next: entries through the last day, finale on the 1st.
create function schedule(p_program bigint)
returns table (first_entry_day date, last_entry_day date, finale_date date, finale_at timestamptz)
language sql stable as $$
  select p.month,
         case p.finale_option when 'last_day' then (p.month + interval '1 month' - interval '2 days')::date
                              else (p.month + interval '1 month' - interval '1 day')::date end,
         case p.finale_option when 'last_day' then (p.month + interval '1 month' - interval '1 day')::date
                              else (p.month + interval '1 month')::date end,
         ((case p.finale_option when 'last_day' then (p.month + interval '1 month' - interval '1 day')::date
                                else (p.month + interval '1 month')::date end + p.finale_time) at time zone b.tz)
    from programs p join breweries b on b.id = p.brewery_id where p.id = p_program;
$$;

create function tickets_held(p_program bigint, p_person bigint) returns int
language sql stable as $$ select count(*)::int from tickets where program_id = p_program and person_id = p_person $$;

-- Add an entry (app check-in that met the stay time, or a mail-in letter on the day received).
-- Returns ok | duplicate | capped | under_21 | excluded | outside_month.
create function add_entry(p_program bigint, p_person bigint, p_method text, p_at timestamptz)
returns text language plpgsql as $$
declare p programs; b breweries; s record; d date; who people;
begin
  select * into p from programs where id = p_program;
  select * into b from breweries where id = p.brewery_id;
  select * into s from schedule(p_program);
  select * into who from people where id = p_person;
  d := entry_day(b.tz, p_at);
  if d < s.first_entry_day or d > s.last_entry_day then return 'outside_month'; end if;
  if who.excluded then return 'excluded'; end if;
  if who.dob > d - interval '21 years' then return 'under_21'; end if;
  if tickets_held(p_program, p_person) >= p.cap then return 'capped'; end if;
  insert into entries (program_id, person_id, entry_day, method, created_at)
  values (p_program, p_person, d, p_method, p_at) on conflict do nothing;
  return case when found then 'ok' else 'duplicate' end;
end $$;

-- Step 1 (when the entry day closes, 4 a.m.): record the seed's fingerprint before anyone can see entries drawn.
create function commit_draw(p_program bigint, p_day date) returns text
language plpgsql as $$
declare seed text := encode(gen_random_bytes(32), 'hex');
begin
  insert into draws (program_id, entry_day, seed_hash, seed)
  values (p_program, p_day, encode(digest(seed, 'sha256'), 'hex'), seed)
  on conflict (program_id, entry_day) do nothing;
  -- seed is stored now but only published (returned by public views) after drawn_at is set.
  return (select seed_hash from draws where program_id = p_program and entry_day = p_day);
end $$;

-- Deterministic pick from a seed: entries ordered by id, index = first 8 bytes of sha256(seed||day) mod n.
create function pick_index(p_seed text, p_day date, p_n int) returns int
language sql immutable as $$
  select (('x' || substr(encode(digest(p_seed || ':' || p_day::text, 'sha256'), 'hex'), 1, 15))::bit(60)::bigint % p_n)::int
$$;

-- Step 2 (9:00 a.m.): draw. Entrants already at the cap are skipped. No entrants = no winner.
create function run_draw(p_program bigint, p_day date, p_at timestamptz default now()) returns jsonb
language plpgsql as $$
declare dr draws; ids bigint[]; n int; w bigint; cap int;
begin
  perform commit_draw(p_program, p_day);
  select * into dr from draws where program_id = p_program and entry_day = p_day for update;
  if dr.drawn_at is not null then return jsonb_build_object('ok', false, 'reason', 'already_drawn'); end if;
  select programs.cap into cap from programs where id = p_program;
  select array_agg(e.id order by e.id) into ids from entries e
   where e.program_id = p_program and e.entry_day = p_day and tickets_held(p_program, e.person_id) < cap;
  n := coalesce(array_length(ids, 1), 0);
  if n = 0 then
    update draws set drawn_at = p_at, eligible = 0, no_winner = true where id = dr.id;
    return jsonb_build_object('ok', true, 'day', p_day, 'no_winner', true);
  end if;
  w := ids[pick_index(dr.seed, p_day, n) + 1];
  update draws set drawn_at = p_at, eligible = n, winner_entry_id = w where id = dr.id;
  insert into tickets (program_id, person_id, draw_id) select p_program, person_id, dr.id from entries where id = w;
  return jsonb_build_object('ok', true, 'day', p_day, 'eligible', n, 'winner_entry', w, 'seed', dr.seed, 'seed_hash', dr.seed_hash);
end $$;

-- Anyone can re-check a drawing from the published seed.
create function verify_draw(p_draw bigint) returns boolean
language sql stable as $$
  select d.no_winner and d.eligible = 0
      or (encode(digest(d.seed, 'sha256'), 'hex') = d.seed_hash
          and d.winner_entry_id = (select (array_agg(e.id order by e.id))[pick_index(d.seed, d.entry_day, d.eligible) + 1]
                                     from entries e
                                    where e.program_id = d.program_id and e.entry_day = d.entry_day
                                      and (select count(*) from tickets t join draws d2 on d2.id = t.draw_id
                                            where t.program_id = d.program_id and t.person_id = e.person_id
                                              and d2.entry_day < d.entry_day) < (select cap from programs where id = d.program_id)))
    from draws d where d.id = p_draw;
$$;

-- Finale: the knockout order is fixed when it starts (shuffle by sha256(seed||ticket id)); the page
-- only reveals it on a timer, so the result stands even if every screen fails.
create function start_finale(p_program bigint, p_at timestamptz) returns jsonb
language plpgsql as $$
declare seed text := encode(gen_random_bytes(32), 'hex'); ord bigint[];
begin
  if exists (select 1 from finales where program_id = p_program and starts_at is not null) then
    return jsonb_build_object('ok', false, 'reason', 'already_started');
  end if;
  select array_agg(id order by digest(seed || ':' || id::text, 'sha256')) into ord from tickets where program_id = p_program;
  insert into finales (program_id, seed_hash, seed, starts_at, knockout_order)
  values (p_program, encode(digest(seed, 'sha256'), 'hex'), seed, p_at, ord)
  on conflict (program_id) do update set starts_at = excluded.starts_at, knockout_order = excluded.knockout_order,
    seed = excluded.seed, seed_hash = excluded.seed_hash;
  return jsonb_build_object('ok', true, 'tickets', coalesce(array_length(ord, 1), 0));
end $$;

-- What the finale page shows at a given moment: tickets out so far, tickets left, winner once one remains.
create function finale_state(p_program bigint, p_at timestamptz default now()) returns jsonb
language sql stable as $$
  with f as (select f.*, p.knockout_seconds from finales f join programs p on p.id = f.program_id where f.program_id = p_program),
  k as (select coalesce(array_length(knockout_order, 1), 0) as n,
               greatest(0, floor(extract(epoch from (p_at - starts_at)) / knockout_seconds))::int as gone, f.* from f)
  select case when k.starts_at is null or p_at < k.starts_at then jsonb_build_object('phase', 'before')
    else jsonb_build_object(
      'phase', case when k.n <= 1 or k.gone >= k.n - 1 then 'done' else 'live' end,
      'out', to_jsonb(k.knockout_order[1:least(k.gone, greatest(k.n - 1, 0))]),
      'left', greatest(k.n - least(k.gone, greatest(k.n - 1, 0)), 0),
      'winner_ticket', case when k.n >= 1 and k.gone >= k.n - 1 then k.knockout_order[k.n] end,
      'next_out_at', case when k.gone < k.n - 1 then k.starts_at + make_interval(secs => (k.gone + 1) * k.knockout_seconds) end,
      'seed_hash', k.seed_hash,
      'seed', case when k.n <= 1 or k.gone >= k.n - 1 then k.seed end) end
  from k;
$$;

-- The 9 a.m. job (pg_cron in a real setup): draws every programme whose previous entry day is due.
create function run_due(p_at timestamptz default now()) returns int
language plpgsql as $$
declare r record; c int := 0;
begin
  for r in select p.id, b.tz, entry_day(b.tz, p_at) - 1 as day, s.first_entry_day, s.last_entry_day
             from programs p join breweries b on b.id = p.brewery_id, schedule(p.id) s
            where (p_at at time zone b.tz)::time >= '09:00' loop
    if r.day between r.first_entry_day and r.last_entry_day
       and not exists (select 1 from draws where program_id = r.id and entry_day = r.day and drawn_at is not null) then
      perform run_draw(r.id, r.day, p_at); c := c + 1;
    end if;
  end loop;
  return c;
end $$;
