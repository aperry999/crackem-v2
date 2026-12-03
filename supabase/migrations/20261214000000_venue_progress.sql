-- "You've been to X of Y breweries" on the brewery page (Aubrey, Dec 3: Kansas City showed 3,074).
-- Only our real cities (Orlando, Charlotte) are a market of their own; every other US brewery sits
-- in a time-zone bucket (us-central, ...), so counting the market counted a whole time zone.
-- Now: our cities count the city as before; anywhere else counts breweries within 25 miles.

create or replace function venue_progress(p_venue text)
returns table (visited int, total int, scope text)
language sql stable security definer set search_path = public as $$
  with v as (select id, market_id, location from venues where id = p_venue),
  area as (
    select o.id from venues o, v
     where o.status = 'active' and o.test_owner is null
       and case when v.market_id like 'us-%' or v.market_id = 'test'
                then v.location is not null and o.location is not null
                     and st_dwithin(o.location, v.location, 25 * 1609.34)
                else o.market_id = v.market_id end
  )
  select (select count(distinct c.venue_id)::int from checkins c join area a on a.id = c.venue_id
           where c.user_id = auth.uid() and c.status = 'confirmed'),
         (select count(*)::int from area),
         (select case when market_id like 'us-%' or market_id = 'test' then 'nearby' else 'city' end from v);
$$;
grant execute on function venue_progress(text) to authenticated;
