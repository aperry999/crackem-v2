-- Test brewery (Aubrey, Dec 3): staff put a private brewery where they're standing to test
-- on-site features (check-in timer, auto check-in, incentives, redeeming) without travelling,
-- including abroad (Spain, Dec 18 - Jan 4). Only its owner sees it: every list of nearby
-- breweries skips venues with a test_owner other than you, Add a brewery never matches it,
-- and its own market ('test', no country) keeps it out of city counts and brewery outreach.

alter table venues add column if not exists test_owner uuid references auth.users(id) on delete cascade;
insert into markets (id, name, tz) values ('test', 'Test', 'UTC') on conflict (id) do nothing;

drop policy if exists "public read" on venues;
create policy "public read" on venues for select using (status = 'active' and test_owner is null);

-- Put (or move) your test brewery here. Staff only. One per person.
-- state 'FL' so incentives (approved states only) can be tried on it anywhere.
create or replace function admin_place_test_venue(p_lat double precision, p_lon double precision)
returns text
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  vid text := 'test-' || left(replace(auth.uid()::text, '-', ''), 12);
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  insert into venues (id, market_id, name, status, tier, location, test_owner, state)
  values (vid, 'test', 'Test brewery', 'active', 'listed',
          st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography, uid, 'FL')
  on conflict (id) do update set location = excluded.location, status = 'active', updated_at = now();
  return vid;
end;
$$;
grant execute on function admin_place_test_venue(double precision, double precision) to authenticated;

-- The lists of nearby breweries, now skipping other people's test breweries.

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
    select v.*, m.tz, st_distance(v.location, me.g) / 1609.34 as mi,
           (p_now at time zone m.tz)::date as today, (p_now at time zone m.tz)::time as now_local
    from venues v join markets m on m.id = v.market_id cross join me
    where v.status = 'active' and (v.test_owner is null or v.test_owner = auth.uid())
      and (st_dwithin(v.location, me.g, p_radius_mi * 1609.34)
           or (v.location is null and st_dwithin(m.center, me.g, (p_radius_mi + 30) * 1609.34)))
  ),
  scored as (
    select b.*, s.open_now as is_open, s.closes_at as close_at,
           case when s.open_now = false then venue_opens_later(b.hours, b.tz, p_now) end as open_at,
           fits_group(b.group_fit, p_kids, p_dog, b.now_local) as fit,
           fd.title as truck, fd.starts_at as fd_start, fd.ends_at as fd_end,
           ev.title as ev_title, ev.starts_at as ev_start,
           (ev.starts_at <= p_now and coalesce(ev.ends_at, ev.starts_at + interval '2 hours') > p_now) as ev_now
    from base b
    cross join lateral venue_open_status(b.hours, b.tz, p_now) s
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
  where v.status = 'active' and (v.test_owner is null or v.test_owner = auth.uid()) and v.location is not null
    and st_dwithin(v.location, here.g, least(p_radius_mi, 100) * 1609.34)
  order by v.location <-> here.g
  limit 300;
$$;


create or replace function geofence_venues(p_lat double precision, p_lon double precision, p_limit int default 20)
returns table (venue_id text, lat double precision, lon double precision)
language sql stable as $$
  select v.id, st_y(v.location::geometry), st_x(v.location::geometry)
  from venues v
  where v.status = 'active' and (v.test_owner is null or v.test_owner = auth.uid()) and v.location is not null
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
  where v.status = 'active' and (v.test_owner is null or v.test_owner = auth.uid()) and v.location is not null
  order by v.location <-> st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography
  limit p_limit;
$$;


create or replace function find_venues(p_q text, p_lat double precision default null, p_lon double precision default null)
returns table (id text, name text, town text, address text, miles double precision,
               lat double precision, lon double precision, hidden boolean)
language sql stable security definer set search_path = public as $$
  select v.id, v.name, v.town, v.address,
         case when p_lat is null or v.location is null then null
              else st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) / 1609.34 end,
         st_y(v.location::geometry), st_x(v.location::geometry), v.status = 'city_guide'
  from venues v
  where v.status in ('active', 'city_guide') and v.test_owner is null and length(trim(p_q)) >= 2
    and replace(v.name, ' ', '') ilike '%' || replace(replace(replace(trim(p_q), '%', ''), '_', ''), ' ', '') || '%'
    and (p_lat is null or v.location is null
         or st_dwithin(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography, 100 * 1609.34))
  order by 5 nulls last, 2
  limit 8;
$$;


create or replace function add_venue(p_name text, p_lat double precision, p_lon double precision,
                                     p_address text default null, p_town text default null,
                                     p_website text default null, p_osm text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  here geography := st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography;
  nm text := left(trim(p_name), 80);
  ex venues;
  mkt text;
  vid text;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if length(nm) < 2 or p_lat is null or p_lon is null then raise exception 'name and location needed'; end if;
  if (select count(*) from venues where added_by = uid and created_at > now() - interval '1 day') >= 3 then
    return jsonb_build_object('ok', false, 'reason', 'too_many');
  end if;
  select * into ex from venues v
   where v.status in ('active', 'city_guide') and v.location is not null and v.test_owner is null
     and (st_dwithin(v.location, here, 60)
          or (st_dwithin(v.location, here, 300)
              and lower(split_part(v.name, ' ', 1)) = lower(split_part(nm, ' ', 1))))
   order by st_distance(v.location, here) limit 1;
  if found then
    -- A brewery we had but kept off the list (inside a city guide): someone wants it, show it.
    if ex.status = 'city_guide' then
      update venues set status = 'active', added_by = coalesce(added_by, uid), updated_at = now() where id = ex.id;
    end if;
    return jsonb_build_object('ok', true, 'venue_id', ex.id, 'existing', true, 'name', ex.name);
  end if;

  select m.id into mkt from markets m
   where m.center is not null and st_dwithin(m.center, here, 60 * 1609.34)
   order by st_distance(m.center, here) limit 1;
  if mkt is null then
    if p_lat between 18 and 23 and p_lon between -161 and -154 then mkt := 'us-hawaii';
    elsif p_lat between 51 and 72 and p_lon < -129 then mkt := 'us-alaska';
    elsif p_lat between 24 and 50 and p_lon between -125 and -66 then
      mkt := case when p_lon > -87 then 'us-eastern' when p_lon > -101.5 then 'us-central'
                  when p_lat between 31.3 and 37 and p_lon between -114.8 and -109 then 'us-arizona'
                  when p_lon > -114.5 then 'us-mountain' else 'us-pacific' end;
    else
      return jsonb_build_object('ok', false, 'reason', 'outside_area');
    end if;
  end if;

  vid := 'u-' || substr(md5(gen_random_uuid()::text), 1, 16);
  insert into venues (id, market_id, name, status, tier, address, town, website, location, added_by)
  values (vid, mkt, nm, 'active', 'listed', nullif(left(trim(p_address), 200), ''), nullif(left(trim(p_town), 80), ''),
          case when p_website ~* '^https?://' then left(p_website, 300) end, here, uid);
  insert into venue_page_requests (venue_id) values (vid) on conflict do nothing;
  return jsonb_build_object('ok', true, 'venue_id', vid, 'existing', false, 'name', nm);
end;
$$;

