-- Breweries everywhere (Aubrey, Dec 2: option A). Every US brewery from Overture Maps is
-- loaded as a Listed venue (ids 'ov-…'): name, pin, address, website, Instagram. No events.
-- Orlando and Charlotte keep their registry venues; an Overture brewery within 150 m of a
-- registry venue is not loaded (or is marked 'duplicate' if the registry venue came later).
--
-- A confirmed check-in at an Overture brewery queues it in venue_page_requests; the nightly
-- run (pipeline/build_pages.py) then reads its website and Instagram bio for hours, logo and
-- menu/tap links, a few per night, most-checked-in first.

-- Time-zone buckets for venues outside the nightly cities (markets need a tz for open-now).
insert into markets (id, name, tz) values
  ('us-eastern', 'US Eastern', 'America/New_York'),
  ('us-central', 'US Central', 'America/Chicago'),
  ('us-mountain', 'US Mountain', 'America/Denver'),
  ('us-arizona', 'Arizona', 'America/Phoenix'),
  ('us-pacific', 'US Pacific', 'America/Los_Angeles'),
  ('us-alaska', 'Alaska', 'America/Anchorage'),
  ('us-hawaii', 'Hawaii', 'Pacific/Honolulu')
on conflict (id) do nothing;

create index if not exists venues_overture_idx on venues (overture_id);

-- Load one batch from pipeline/overture_breweries.py (service key only).
-- p_rows: [{id, overture_id, name, address, town, website, instagram, lat, lon, market_id, closed}]
create or replace function upsert_overture_venues(p_rows jsonb)
returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  with r as (
    select x.*, st_setsrid(st_makepoint(x.lon, x.lat), 4326)::geography as g
    from jsonb_to_recordset(p_rows) as x(id text, overture_id text, name text, address text, town text,
                                         website text, instagram text, lat double precision,
                                         lon double precision, market_id text, closed boolean)
  ), fresh as (
    select r.* from r
    where not exists (                       -- already a registry venue (nightly cities)
      select 1 from venues v
       where v.id not like 'ov-%' and v.status = 'active'
         and (v.overture_id = r.overture_id or st_dwithin(v.location, r.g, 150)))
  ), up as (
    insert into venues (id, market_id, name, status, tier, website, instagram_handle, address, town,
                        location, overture_id)
    select id, market_id, name, case when closed then 'closed' else 'active' end, 'listed',
           nullif(website, ''), nullif(instagram, ''), nullif(address, ''), nullif(town, ''), g, overture_id
    from fresh
    on conflict (id) do update set
      market_id = excluded.market_id, name = excluded.name,
      status = case when excluded.status = 'closed' then 'closed'
                    when venues.status = 'closed' then 'active' else venues.status end,
      website = coalesce(venues.website, excluded.website),
      instagram_handle = coalesce(venues.instagram_handle, excluded.instagram_handle),
      address = excluded.address, town = excluded.town, location = excluded.location,
      overture_id = excluded.overture_id, updated_at = now()
    returning 1
  )
  select count(*) into n from up;

  -- A registry venue added later next to an Overture one: hide the Overture copy.
  update venues o set status = 'duplicate', updated_at = now()
   where o.id like 'ov-%' and o.status = 'active'
     and exists (select 1 from venues v where v.id not like 'ov-%' and v.status = 'active'
                   and st_dwithin(v.location, o.location, 150));
  return n;
end;
$$;
revoke execute on function upsert_overture_venues(jsonb) from public, anon, authenticated;

-- Pages to build from a check-in.
create table venue_page_requests (
  venue_id         text primary key references venues(id) on delete cascade,
  checkins         int not null default 1,
  first_checkin_at timestamptz not null default now(),
  last_checkin_at  timestamptz not null default now(),
  built_at         timestamptz,              -- last time build_pages.py read it
  found            text[]                    -- what it found: hours, logo, menu, taps
);
alter table venue_page_requests enable row level security;   -- service key only

create or replace function queue_venue_page() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'confirmed' and new.venue_id like 'ov-%'
     and (tg_op = 'INSERT' or old.status is distinct from 'confirmed') then
    insert into venue_page_requests (venue_id) values (new.venue_id)
    on conflict (venue_id) do update
      set checkins = venue_page_requests.checkins + 1, last_checkin_at = now();
  end if;
  return new;
end;
$$;
create trigger checkins_queue_page after insert or update of status on checkins
  for each row execute function queue_venue_page();

-- My city: the nightly city you're in (within 60 miles of its center), or none.
create or replace function my_city(p_lat double precision, p_lon double precision)
returns table (id text, name text, miles double precision)
language sql stable as $$
  select m.id, m.name, st_distance(m.center, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) / 1609.34
  from markets m
  where m.center is not null
    and st_dwithin(m.center, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography, 60 * 1609.34)
  order by 3
  limit 1;
$$;
