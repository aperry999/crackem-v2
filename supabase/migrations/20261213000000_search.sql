-- Search breweries by name from the home screen (Aubrey, Dec 3: "search should be just for the
-- name. sun creek should find suncreek").
--
-- Matching ignores case, spaces and punctuation ("sun creek" finds SunCreek, "hansons" finds
-- Hanson's). Each word also matches on its own, in any order, and filler words like "brewing" or
-- "co" are dropped, so "sun creek brewery" still finds "SunCreek Brewing Company".
-- Everywhere in the app's list (not just nearby). Names that start with the search come first,
-- then the closest.

create or replace function name_key(p text) returns text
language sql immutable as $$
  select regexp_replace(lower(coalesce(p, '')), '[^a-z0-9]+', '', 'g');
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
     and (v.test_owner is null or v.test_owner = auth.uid())
     and (name_key(v.name) like '%' || q.whole || '%'
          or (cardinality(q.words) > 0
              and not exists (select 1 from unnest(q.words) w where name_key(v.name) not like '%' || w || '%')))
   order by name_key(v.name) like q.whole || '%' desc, 6 nulls last, v.name
   limit 30;
$$;
grant execute on function search_venues(text, double precision, double precision) to anon, authenticated;
