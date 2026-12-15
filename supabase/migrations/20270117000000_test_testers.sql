-- Testers for a test brewery (Aubrey, Dec 15): staff add email addresses in the app, and people
-- signed in with one of those emails see that staff member's test brewery like its owner does
-- (nearby lists, map, search, auto check-in, its page, Spin Day demo, Liebation nights there),
-- and get the Liebation feature flag so they can play. They are not staff: they can place in
-- Liebation and nothing else of staff's opens up. Matching is by the account's sign-in email.

create table if not exists test_venue_testers (
  owner uuid not null references auth.users(id) on delete cascade,
  email text not null check (email = lower(trim(email)) and email like '%_@_%'),
  added_at timestamptz not null default now(),
  primary key (owner, email)
);
alter table test_venue_testers enable row level security;  -- read and written only through the functions below

create or replace function my_sign_in_email() returns text
language sql stable security definer set search_path = public as $$
  select lower(email) from auth.users where id = auth.uid();
$$;

-- Can the signed-in person see a test brewery owned by p_owner? Never true for a real brewery (null owner).
create or replace function sees_test_venue(p_owner uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select p_owner is not null and auth.uid() is not null
     and (p_owner = auth.uid()
          or exists (select 1 from test_venue_testers t where t.owner = p_owner and t.email = my_sign_in_email()));
$$;

create or replace function is_test_tester() returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and exists (select 1 from test_venue_testers t where t.email = my_sign_in_email());
$$;

drop policy if exists "public read" on venues;
create policy "public read" on venues for select
  using (status = 'active' and (test_owner is null or sees_test_venue(test_owner)));

-- Testers get Liebation (flag dont_crack) while it's still staff-only.
create or replace function flag_on(p_key text)
returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select enabled from flags where key = p_key), false)
      or exists (select 1 from flag_users where key = p_key and user_id = auth.uid())
      or (p_key = 'dont_crack' and is_test_tester());
$$;

-- Staff: your own tester list.
create or replace function admin_test_testers() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
            'email', t.email, 'added_at', t.added_at,
            'signed_up', exists (select 1 from auth.users u where lower(u.email) = t.email))
          order by t.added_at desc)
     from test_venue_testers t where t.owner = auth.uid()), '[]');
end;
$$;

create or replace function admin_add_test_tester(p_email text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare em text := lower(trim(p_email));
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    return jsonb_build_object('ok', false, 'reason', 'bad_email');
  end if;
  if (select count(*) from test_venue_testers where owner = auth.uid()) >= 200 then
    return jsonb_build_object('ok', false, 'reason', 'too_many');
  end if;
  insert into test_venue_testers (owner, email) values (auth.uid(), em) on conflict do nothing;
  return jsonb_build_object('ok', true, 'email', em);
end;
$$;

create or replace function admin_remove_test_tester(p_email text) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  delete from test_venue_testers where owner = auth.uid() and email = lower(trim(p_email));
  return found;
end;
$$;

revoke execute on function my_sign_in_email() from public, anon;
grant execute on function sees_test_venue(uuid), is_test_tester(), my_sign_in_email() to authenticated;
grant execute on function admin_test_testers(), admin_add_test_tester(text), admin_remove_test_tester(text) to authenticated;

-- Every place that showed a test brewery to its owner now also shows it to that owner's testers.
create or replace function home_places(p_lat double precision, p_lon double precision,
                                       p_radius_mi double precision default 10,
                                       p_kids boolean default false, p_dog boolean default false,
                                       p_now timestamptz default now(), p_limit int default 30)
returns table (venue_id text, name text, tier venue_tier, town text, miles double precision,
               open_now boolean, closes_at timestamptz, opens_at timestamptz, hours_source text,
               fits boolean, group_fit jsonb,
               food_title text, food_starts_at timestamptz, food_ends_at timestamptz,
               event_title text, event_starts_at timestamptz, event_on_now boolean,
               last_checkin timestamptz)
language sql stable as $$
  with me as (select st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography as g),
  base as (
    select v.*, coalesce(v.tz, m.tz) as ltz, st_distance(v.location, me.g) / 1609.34 as mi,
           (p_now at time zone coalesce(v.tz, m.tz))::date as today, (p_now at time zone coalesce(v.tz, m.tz))::time as now_local
    from venues v join markets m on m.id = v.market_id cross join me
    where v.status = 'active' and (v.test_owner is null or sees_test_venue(v.test_owner))
      and (st_dwithin(v.location, me.g, p_radius_mi * 1609.34)
           or (v.location is null and st_dwithin(m.center, me.g, (p_radius_mi + 30) * 1609.34)))
  ),
  scored as (
    select b.*, s.open_now as is_open, s.closes_at as close_at,
           case when s.open_now = false then venue_opens_later(b.hours, b.ltz, p_now) end as open_at,
           fits_group(b.group_fit, p_kids, p_dog, b.now_local) as fit,
           fd.title as truck, fd.starts_at as fd_start, fd.ends_at as fd_end,
           ev.title as ev_title, ev.starts_at as ev_start,
           (ev.starts_at <= p_now and coalesce(ev.ends_at, ev.starts_at + interval '2 hours') > p_now) as ev_now
    from base b
    cross join lateral venue_open_status(b.hours, b.ltz, p_now) s
    -- food tonight: a food truck or food special posted for today that hasn't ended
    left join lateral (
      select e.title, e.starts_at, e.ends_at from events e
       where e.venue_id = b.id and e.event_date = b.today and e.gone_at is null
         and e.category like 'food_truck%'
         and (e.ends_at is null or e.ends_at > p_now)
       order by e.starts_at nulls last
       limit 1) fd on true
    left join lateral (
      select e.title, e.starts_at, e.ends_at from events e
       where e.venue_id = b.id and e.event_date = b.today and e.gone_at is null
         and coalesce(e.category, '') not like 'food_truck%'
         and (e.ends_at is null or e.ends_at > p_now)
         and (e.starts_at is null or e.ends_at is not null or e.starts_at > p_now - interval '3 hours')
       order by (e.starts_at is null), e.starts_at
       limit 1) ev on true
  )
  select id, name, tier, town, mi, is_open, close_at, open_at, hours_source, fit, group_fit,
         truck, fd_start, fd_end, ev_title, ev_start, coalesce(ev_now, false),
         (select max(c.confirmed_at) from checkins c
           where c.user_id = auth.uid() and c.venue_id = scored.id and c.status = 'confirmed')
  from scored
  where fit is distinct from false
  order by (mi is null), mi
  limit p_limit;
$$;


create or replace function map_venues(p_lat double precision, p_lon double precision, p_radius_mi double precision default 15)
returns table (venue_id text, name text, town text, lat double precision, lon double precision,
               miles double precision, open_now boolean, closes_at timestamptz)
language sql stable security definer set search_path = public as $$
  with here as (select st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography g)
  select v.id, v.name, v.town, st_y(v.location::geometry), st_x(v.location::geometry),
         st_distance(v.location, here.g) / 1609.34, s.open_now, s.closes_at
  from venues v
  cross join here
  join markets m on m.id = v.market_id
  cross join lateral venue_open_status(v.hours, m.tz, now()) s
  where v.status = 'active' and (v.test_owner is null or sees_test_venue(v.test_owner)) and v.location is not null
    and st_dwithin(v.location, here.g, least(p_radius_mi, 100) * 1609.34)
  order by v.location <-> here.g
  limit 300;
$$;


create or replace function geofence_venues(p_lat double precision, p_lon double precision, p_limit int default 20)
returns table (venue_id text, lat double precision, lon double precision)
language sql stable as $$
  select v.id, st_y(v.location::geometry), st_x(v.location::geometry)
  from venues v
  where v.status = 'active' and (v.test_owner is null or sees_test_venue(v.test_owner)) and v.location is not null
  order by v.location <-> st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography
  limit least(p_limit, 20);
$$;


create or replace function nearby_venues(p_lat double precision, p_lon double precision,
                                         p_limit int default 10)
returns table (venue_id text, name text, tier venue_tier, hours jsonb, hours_source text,
               town text, miles double precision)
language sql stable as $$
  select v.id, v.name, v.tier, v.hours, v.hours_source, v.town,
         st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) / 1609.34
  from venues v
  where v.status = 'active' and (v.test_owner is null or sees_test_venue(v.test_owner)) and v.location is not null
  order by v.location <-> st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography
  limit p_limit;
$$;


create or replace function search_venues(p_q text, p_lat double precision default null, p_lon double precision default null)
returns table (venue_id text, name text, town text, state text, tier text, miles double precision)
language sql stable security definer set search_path = public as $$
  with q as (
    select name_key(p_q) as whole,
           coalesce(array(select name_key(w) from regexp_split_to_table(lower(p_q), '\s+') w
                           where name_key(w) <> ''
                             and name_key(w) not in ('the', 'brewery', 'breweries', 'brewing', 'brew', 'brewpub',
                                                     'company', 'co', 'beer', 'beers', 'taproom', 'and')), '{}') as words
  )
  select v.id, v.name, v.town, coalesce(v.state, m.state), v.tier,
         case when p_lat is null or v.location is null then null
              else st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) / 1609.34 end
    from venues v join markets m on m.id = v.market_id, q
   where length(q.whole) >= 2
     and v.status = 'active'
     and (v.test_owner is null or sees_test_venue(v.test_owner))
     and (name_key(v.name) like '%' || q.whole || '%'
          or (cardinality(q.words) > 0
              and not exists (select 1 from unnest(q.words) w where name_key(v.name) not like '%' || w || '%')))
   order by name_key(v.name) like q.whole || '%' desc, 6 nulls last, v.name
   limit 30;
$$;


create or replace function dc_visible(p_night dc_nights) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select v.test_owner is null or sees_test_venue(v.test_owner) from venues v where v.id = p_night.venue_id), false)
         or is_admin();
$$;


create or replace function spin_status(p_venue text)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  s venue_spins;
  v venues;
  today date;
  r spin_results;
  is_day boolean;
  demo boolean;
begin
  if not flag_on('spin_day') then return null; end if;
  select * into s from venue_spins where venue_id = p_venue and active;
  if not found then return null; end if;
  select * into v from venues where id = p_venue;
  today := venue_local_date(p_venue);
  is_day := extract(dow from today)::int = any(s.spin_days);
  demo := is_admin() or (v.test_owner is not null and sees_test_venue(v.test_owner));
  select * into r from spin_results where user_id = auth.uid() and venue_id = p_venue and local_date = today;
  if not is_day and not demo and r.id is null then return null; end if;   -- only on the picked days
  return jsonb_build_object(
    'day_name', trim(to_char(today, 'Day')),
    'days', spin_days_text(s.spin_days),
    'is_day', is_day,
    'can_spin', auth.uid() is not null and r.id is null and (is_day or demo),
    'prizes', (select jsonb_agg(p->>'label') from jsonb_array_elements(s.prizes) p),
    'result', case when r.id is null then null else jsonb_build_object(
       'id', r.id, 'prize_index', r.prize_index, 'label', r.label, 'details', r.details,
       'is_prize', r.is_prize, 'redeemed_at', r.redeemed_at) end);
end;
$$;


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
  if not (extract(dow from today)::int = any(s.spin_days)) and not is_admin() and not sees_test_venue(v.test_owner) then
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
