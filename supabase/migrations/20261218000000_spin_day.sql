-- Spin Day (Aubrey, Dec 4): visit a participating brewery on the day it picks (each brewery sets
-- its own day; Tuesday until set) and get one free spin of a prize wheel. Free for everyone (no Plus, no purchase).
-- Each brewery sets its own prizes and odds, under its own rules; staff enter them in Edit
-- listing for now. A win is shown to the bartender, who taps Redeem, like an incentive.
-- Good for the rest of that day only.
--
-- Behind flag 'spin_day' (on for admins only) until Aubrey turns it on. Brewery-funded prizes
-- are on the attorney's list (Dec 17): keep prizes editable, nothing hardcoded.
-- Admins can spin any day (to show it), and anyone can spin at their own test brewery any day.

insert into flags (key, enabled, note) values
  ('spin_day', false, 'Spin Day on brewery pages; on for admins via flag_users')
on conflict (key) do nothing;
insert into flag_users (key, user_id) select 'spin_day', user_id from admins on conflict do nothing;

create table if not exists venue_spins (
  venue_id    text primary key references venues(id) on delete cascade,
  active      boolean not null default true,
  spin_dow    int not null default 2 check (spin_dow between 0 and 6),   -- 0 Sunday ... 2 Tuesday
  prizes      jsonb not null,   -- [{"label": "$1 off", "weight": 3, "details": "..."}], 3 to 8 of them
  updated_at  timestamptz not null default now(),
  check (jsonb_typeof(prizes) = 'array' and jsonb_array_length(prizes) between 3 and 8)
);
create table if not exists spin_results (
  id           bigint generated always as identity primary key,
  venue_id     text not null references venues(id) on delete cascade,
  user_id      uuid not null references auth.users(id) on delete cascade,
  local_date   date not null,
  prize_index  int not null,
  label        text not null,
  details      text,
  is_prize     boolean not null,
  spun_at      timestamptz not null default now(),
  redeemed_at  timestamptz,
  unique (user_id, venue_id, local_date)
);
alter table venue_spins enable row level security;
alter table spin_results enable row level security;
drop policy if exists "own spins" on spin_results;
create policy "own spins" on spin_results for select using (user_id = auth.uid());

create or replace function venue_local_date(p_venue text, p_at timestamptz default now()) returns date
language sql stable security definer set search_path = public as $$
  select (p_at at time zone coalesce(nullif(m.tz, 'UTC'), 'America/New_York'))::date
    from venues v join markets m on m.id = v.market_id where v.id = p_venue;
$$;

-- What the brewery page shows.
create or replace function spin_status(p_venue text)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  s venue_spins;
  v venues;
  today date;
  r spin_results;
  is_day boolean;
begin
  if not flag_on('spin_day') then return null; end if;
  select * into s from venue_spins where venue_id = p_venue and active;
  if not found then return null; end if;
  select * into v from venues where id = p_venue;
  today := venue_local_date(p_venue);
  is_day := extract(dow from today) = s.spin_dow;
  select * into r from spin_results where user_id = auth.uid() and venue_id = p_venue and local_date = today;
  return jsonb_build_object(
    'day_name', trim(to_char(date '2026-12-06' + s.spin_dow, 'Day')),   -- Dec 6 2026 is a Sunday
    'is_day', is_day,
    'can_spin', auth.uid() is not null and r.id is null
                and (is_day or is_admin() or v.test_owner is not distinct from auth.uid() and v.test_owner is not null),
    'prizes', (select jsonb_agg(p->>'label') from jsonb_array_elements(s.prizes) p),
    'result', case when r.id is null then null else jsonb_build_object(
       'id', r.id, 'prize_index', r.prize_index, 'label', r.label, 'details', r.details,
       'is_prize', r.is_prize, 'redeemed_at', r.redeemed_at) end);
end;
$$;
grant execute on function spin_status(text) to anon, authenticated;

-- Spin: must be at the brewery (150 m, like check-in). The server picks the prize by weight.
create or replace function spin_wheel(p_venue text, p_lat float8, p_lon float8, p_mocked boolean default false)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  s venue_spins;
  v venues;
  today date;
  total numeric;
  pick numeric;
  acc numeric := 0;
  idx int := 0;
  p jsonb;
  chosen jsonb;
  chosen_i int;
  rid bigint;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if not flag_on('spin_day') then return jsonb_build_object('ok', false, 'reason', 'off'); end if;
  select * into s from venue_spins where venue_id = p_venue and active;
  if not found then return jsonb_build_object('ok', false, 'reason', 'off'); end if;
  select * into v from venues where id = p_venue;
  today := venue_local_date(p_venue);
  if extract(dow from today) <> s.spin_dow and not is_admin() and v.test_owner is distinct from uid then
    return jsonb_build_object('ok', false, 'reason', 'not_today');
  end if;
  if p_mocked then return jsonb_build_object('ok', false, 'reason', 'mock_location'); end if;
  if v.location is null or p_lat is null
     or st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) > 150 then
    return jsonb_build_object('ok', false, 'reason', 'too_far');
  end if;
  perform pg_advisory_xact_lock(hashtextextended(uid::text || ':spin:' || p_venue, 0));
  if exists (select 1 from spin_results where user_id = uid and venue_id = p_venue and local_date = today) then
    return jsonb_build_object('ok', false, 'reason', 'already_spun');
  end if;
  select sum(greatest(coalesce((x->>'weight')::numeric, 1), 0)) into total from jsonb_array_elements(s.prizes) x;
  pick := random() * total;
  for p in select * from jsonb_array_elements(s.prizes) loop
    acc := acc + greatest(coalesce((p->>'weight')::numeric, 1), 0);
    if chosen is null and pick < acc then chosen := p; chosen_i := idx; end if;
    idx := idx + 1;
  end loop;
  if chosen is null then chosen := s.prizes -> (jsonb_array_length(s.prizes) - 1); chosen_i := jsonb_array_length(s.prizes) - 1; end if;
  insert into spin_results (venue_id, user_id, local_date, prize_index, label, details, is_prize)
  values (p_venue, uid, today, chosen_i, chosen->>'label', nullif(chosen->>'details', ''),
          coalesce((chosen->>'no_prize')::boolean, false) = false)
  returning id into rid;
  return jsonb_build_object('ok', true, 'id', rid, 'prize_index', chosen_i, 'label', chosen->>'label',
                            'details', nullif(chosen->>'details', ''),
                            'is_prize', coalesce((chosen->>'no_prize')::boolean, false) = false);
end;
$$;
grant execute on function spin_wheel(text, float8, float8, boolean) to authenticated;

-- The bartender's tap. Same day only, once.
create or replace function redeem_spin(p_result bigint)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare r spin_results;
begin
  select * into r from spin_results where id = p_result and user_id = auth.uid() for update;
  if not found or not r.is_prize then return jsonb_build_object('ok', false, 'reason', 'gone'); end if;
  if r.redeemed_at is not null then return jsonb_build_object('ok', false, 'reason', 'used', 'redeemed_at', r.redeemed_at); end if;
  if r.local_date <> venue_local_date(r.venue_id) then return jsonb_build_object('ok', false, 'reason', 'expired'); end if;
  update spin_results set redeemed_at = now() where id = r.id;
  return jsonb_build_object('ok', true, 'redeemed_at', now());
end;
$$;
grant execute on function redeem_spin(bigint) to authenticated;

-- Staff: set a brewery's wheel in Edit listing. p_prizes [{"label","weight","details","no_prize"}].
create or replace function admin_set_spin(p_venue text, p_active boolean, p_dow int, p_prizes jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if not p_active and p_prizes is null then
    update venue_spins set active = false, updated_at = now() where venue_id = p_venue;
    return jsonb_build_object('ok', true, 'active', false);
  end if;
  insert into venue_spins (venue_id, active, spin_dow, prizes) values (p_venue, p_active, coalesce(p_dow, 2), p_prizes)
  on conflict (venue_id) do update set active = excluded.active, spin_dow = excluded.spin_dow,
    prizes = excluded.prizes, updated_at = now();
  return jsonb_build_object('ok', true, 'active', p_active);
end;
$$;
grant execute on function admin_set_spin(text, boolean, int, jsonb) to authenticated;

create or replace function admin_get_spin(p_venue text)
returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('active', active, 'spin_dow', spin_dow, 'prizes', prizes)
    from venue_spins where venue_id = p_venue and is_admin();
$$;
grant execute on function admin_get_spin(text) to authenticated;

-- Starting wheels for the demo: Ivanhoe Park Lager House and every test brewery. Placeholder
-- prizes only; Aubrey edits them in Edit listing to match the brewery's own rules.
insert into venue_spins (venue_id, prizes)
select id, '[{"label":"$1 off","weight":4},{"label":"10% off merch","weight":3},{"label":"Free sticker","weight":4},
             {"label":"$2 off","weight":2},{"label":"Next time!","weight":5,"no_prize":true},{"label":"Free koozie","weight":2}]'::jsonb
  from venues where id = 'ivanhoe-park-lager-house' or test_owner is not null
on conflict (venue_id) do nothing;
