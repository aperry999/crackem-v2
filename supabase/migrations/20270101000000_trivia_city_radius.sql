-- Trivia city boards: a brewery outside a nightly city's own list (Overture "us-" listing) but
-- within 50 miles of that city's center now plays on that city's board, not a separate town board.
-- Found 2026-12-11: Hourglass District (2500 Curry Ford Rd, Orlando) is an Overture listing, so its
-- rounds went to "town:orlando,fl" and it never appeared on the Orlando standings.
-- 50 miles = the same radius that hides Overture copies inside a city guide.
create or replace function trivia_city_key(p_venue text) returns text
language sql stable security definer set search_path = public as $$
  select case when v.market_id like 'us-%' or v.market_id = 'test'
              then coalesce(
                     (select m.id from markets m
                       where m.id not like 'us-%' and m.center is not null and v.market_id <> 'test'
                         and st_dwithin(m.center::geography, v.location, 80467)
                       order by st_distance(m.center::geography, v.location) limit 1),
                     'town:' || lower(coalesce(v.town, '?')) || ',' || lower(coalesce(v.state, '?')))
              else v.market_id end
    from venues v where v.id = p_venue;
$$;
create or replace function trivia_city_name(p_venue text) returns text
language sql stable security definer set search_path = public as $$
  select coalesce(
           (select m.name from markets m where m.id = trivia_city_key(p_venue)),
           (select coalesce(v.town, 'Your area') from venues v where v.id = p_venue));
$$;
-- Move rounds already played onto the right board.
update trivia_rounds r set city_key = trivia_city_key(r.venue_id)
 where r.city_key is distinct from trivia_city_key(r.venue_id);
