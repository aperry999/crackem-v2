-- Add a brewery: also find breweries we have but keep off the list inside Orlando/Charlotte
-- (Overture rows marked 'city_guide'). Picking one makes it visible (add_venue reveals it), so a
-- brewery like Suncreek in Clermont can be added from anywhere, not only by standing in it.
drop function if exists find_venues(text, double precision, double precision);
create function find_venues(p_q text, p_lat double precision default null, p_lon double precision default null)
returns table (id text, name text, town text, address text, miles double precision,
               lat double precision, lon double precision, hidden boolean)
language sql stable security definer set search_path = public as $$
  select v.id, v.name, v.town, v.address,
         case when p_lat is null or v.location is null then null
              else st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) / 1609.34 end,
         st_y(v.location::geometry), st_x(v.location::geometry), v.status = 'city_guide'
  from venues v
  where v.status in ('active', 'city_guide') and length(trim(p_q)) >= 2
    and replace(v.name, ' ', '') ilike '%' || replace(replace(replace(trim(p_q), '%', ''), '_', ''), ' ', '') || '%'
    and (p_lat is null or v.location is null
         or st_dwithin(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography, 100 * 1609.34))
  order by 5 nulls last, 2
  limit 8;
$$;
grant execute on function find_venues(text, double precision, double precision) to anon, authenticated;
