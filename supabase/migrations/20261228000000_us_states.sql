-- State from the pin (Aubrey, Dec 6): venues.state was empty for every venue, and the nightly
-- website backfill works Florida first. us_states holds public-domain state outlines
-- (Census cartographic boundaries 1:5,000,000, 2019, as GeoJSON from github.com/loganpowell/census-geojson
-- GeoJSON/5m/2019/state.json, md5 21f990d92f83fd37d232b48f8569eeea), loaded with load_us_states().
-- A venue gets the state its pin is in, else the nearest state within 30 km (pins on a pier or a
-- small island). Overture's address state, loaded monthly, replaces it (upsert_overture_venues).

create table if not exists us_states (code text primary key, geom geometry(MultiPolygon, 4326) not null);
create index if not exists us_states_geom_idx on us_states using gist (geom);
alter table us_states enable row level security;

-- p: a GeoJSON FeatureCollection; each feature carries properties.STUSPS ("FL") or a state name.
create or replace function load_us_states(p jsonb) returns int
language plpgsql set search_path = public as $$
declare n int;
begin
  insert into us_states (code, geom)
  select coalesce(f->'properties'->>'STUSPS', c.code), st_multi(st_collectionextract(st_makevalid(st_setsrid(st_geomfromgeojson(f->'geometry'), 4326)), 3))
    from jsonb_array_elements(p->'features') f
    left join (values ('Alabama','AL'),('Alaska','AK'),('Arizona','AZ'),('Arkansas','AR'),('California','CA'),
                 ('Colorado','CO'),('Connecticut','CT'),('Delaware','DE'),('District of Columbia','DC'),
                 ('Florida','FL'),('Georgia','GA'),('Hawaii','HI'),('Idaho','ID'),('Illinois','IL'),
                 ('Indiana','IN'),('Iowa','IA'),('Kansas','KS'),('Kentucky','KY'),('Louisiana','LA'),
                 ('Maine','ME'),('Maryland','MD'),('Massachusetts','MA'),('Michigan','MI'),('Minnesota','MN'),
                 ('Mississippi','MS'),('Missouri','MO'),('Montana','MT'),('Nebraska','NE'),('Nevada','NV'),
                 ('New Hampshire','NH'),('New Jersey','NJ'),('New Mexico','NM'),('New York','NY'),
                 ('North Carolina','NC'),('North Dakota','ND'),('Ohio','OH'),('Oklahoma','OK'),('Oregon','OR'),
                 ('Pennsylvania','PA'),('Rhode Island','RI'),('South Carolina','SC'),('South Dakota','SD'),
                 ('Tennessee','TN'),('Texas','TX'),('Utah','UT'),('Vermont','VT'),('Virginia','VA'),
                 ('Washington','WA'),('West Virginia','WV'),('Wisconsin','WI'),('Wyoming','WY'),
                 ('Puerto Rico','PR')) as c(name, code)
      on c.name = coalesce(f->'properties'->>'name', f->'properties'->>'NAME')
   where coalesce(f->'properties'->>'STUSPS', c.code) is not null
  on conflict (code) do update set geom = excluded.geom;
  get diagnostics n = row_count;
  return n;
end;
$$;
revoke execute on function load_us_states(jsonb) from public, anon, authenticated;

create or replace function state_at(p geography) returns text
language sql stable set search_path = public as $$
  select coalesce(
    (select code from us_states where st_intersects(geom, p::geometry) limit 1),
    (select code from us_states where st_dwithin(geom::geography, p, 30000)
      order by st_distance(geom::geography, p) limit 1));
$$;

-- New venues (and moved pins with no state yet) get one on the way in.
create or replace function venues_fill_state() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.state is null and new.location is not null then
    new.state := state_at(new.location);
  end if;
  return new;
end;
$$;
drop trigger if exists venues_fill_state on venues;
create trigger venues_fill_state before insert or update of location on venues
  for each row execute function venues_fill_state();
