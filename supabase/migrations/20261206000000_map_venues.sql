-- Map view on Nearby (Aubrey, Dec 2): every active brewery in the visible area, with its pin
-- and open-now dot. Nearest to the map's center first, at most 300.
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
  where v.status = 'active' and v.location is not null
    and st_dwithin(v.location, here.g, least(p_radius_mi, 100) * 1609.34)
  order by v.location <-> here.g
  limit 300;
$$;
grant execute on function map_venues(double precision, double precision, double precision) to anon, authenticated;
