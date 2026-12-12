-- Trivia: is this phone at the brewery right now? (Aubrey, Dec 12: after leaving for home, the
-- card still offered round 2.) Starting a round was already refused beyond 150 m (trivia_start);
-- this lets the app stop offering Play/Round 2 away from the taproom. Same 150 m rule.
create or replace function trivia_here(p_venue text, p_lat double precision, p_lon double precision)
returns boolean
language sql stable security definer set search_path = public as $$
  select v.location is not null and p_lat is not null and p_lon is not null
     and st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) <= 150
    from venues v where v.id = p_venue;
$$;
grant execute on function trivia_here(text, double precision, double precision) to authenticated;
