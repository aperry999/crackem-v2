-- Add a brewery finds places that aren't venues yet (migration 20270203000000_place_candidates.sql).
-- Run on the scratch DB after the migrations; everything is rolled back. A clean run ends with "ALL PASSED".
\set ON_ERROR_STOP 1
begin;
create function pg_temp.ok(c boolean, msg text) returns void language plpgsql as $$
begin if c is not true then raise exception 'FAIL: %', msg; end if; raise notice 'ok: %', msg; end $$;
insert into auth.users values ('99999999-9999-9999-9999-999999999999','t@x.co') on conflict do nothing;
select set_config('test.uid', '99999999-9999-9999-9999-999999999999', true);
delete from place_candidates;
select load_place_candidates('[
 {"id":"ov-pc0000000000099s","overture_id":"pc-99s","name":"99 Bottles","full_name":"99 Bottles | Craft Beer Bar • Wine Bar","category":"restaurant","address":"1445 2nd St, Sarasota","town":"Sarasota","state":"FL","website":"","instagram":"","lat":27.3381,"lon":-82.5414},
 {"id":"ov-pc0000000000099m","overture_id":"pc-99m","name":"99 Bottles","full_name":"99 Bottles","category":"food_and_beverage_store","address":"1 Ocean Blvd, Myrtle Beach","town":"Myrtle Beach","state":"SC","website":"https://99.example","instagram":"ninetynine","lat":33.69,"lon":-78.89},
 {"id":"ov-pc00000000spill","overture_id":"pc-spill","name":"Spill Wine and Craft Beer Bar","full_name":"Spill Wine and Craft Beer Bar","category":"bar","address":"Winter Springs","town":"Winter Springs","state":"FL","website":"","instagram":"","lat":28.69,"lon":-81.27},
 {"id":"ov-pc000000000twin","overture_id":"pc-twin","name":"Lumen Brewing","full_name":"Lumen Brewing Taproom","category":"bar","address":"x","town":"T","state":"FL","website":"","instagram":"","lat":30.0,"lon":-85.0}
]'::jsonb, 'test-1');
-- A venue at the same spot as one candidate (registry venue): the candidate isn't shown twice.
insert into venues (id, market_id, name, status, tier, location) values ('u-pc-lumen', 'us-eastern', 'Lumen Brewing', 'active', 'listed',
  st_setsrid(st_makepoint(-85.0003, 30.0), 4326)::geography);
-- A different bar 40 m from 99 Bottles.
insert into venues (id, market_id, name, status, tier, location) values ('u-pc-decoy', 'us-eastern', 'Gator Taproom', 'active', 'listed',
  st_setsrid(st_makepoint(-82.5410, 27.3381), 4326)::geography);

\echo -- search
select * from find_venues('99 bottles craft beer and wine bar', 28.54, -81.38) limit 1 \gset f_
select pg_temp.ok(:'f_id' = 'ov-pc0000000000099s' and :'f_hidden'::boolean, 'a long, reworded name finds the Sarasota place first, 109 miles away');
select pg_temp.ok((select id from find_venues('99 bottles sarasota', 33.69, -78.89) limit 1) = 'ov-pc0000000000099s', 'a town in the search picks that town over a nearer one');
select pg_temp.ok((select id from find_venues('99 bottles', 33.69, -78.89) limit 1) = 'ov-pc0000000000099m', 'same score: nearest first');
select pg_temp.ok((select count(*) from find_venues('lumen brewing', 30, -85) where id = 'ov-pc000000000twin') = 0
                  and (select count(*) from find_venues('lumen brewing', 30, -85) where id = 'u-pc-lumen') = 1, 'a place next to a same-name venue shows once, as the venue');
select pg_temp.ok((select count(*) from find_venues('99 bottles', null, null)) = 2, 'works without a location');

\echo -- adding a picked place
select add_venue(:'f_name', :'f_lat', :'f_lon', :'f_address', :'f_town', null, null) as a \gset
select pg_temp.ok((:'a'::jsonb)->>'venue_id' = 'ov-pc0000000000099s' and not ((:'a'::jsonb)->>'existing')::boolean,
  'becomes its own venue, not the bar 40 m away: ' || :'a');
select pg_temp.ok((select status = 'active' and state = 'FL' and overture_id = 'pc-99s' and address = '1445 2nd St, Sarasota' and name = '99 Bottles'
                     and added_by is not null from venues where id = 'ov-pc0000000000099s'), 'venue keeps the place''s details');
select pg_temp.ok(not exists (select 1 from place_candidates where id = 'ov-pc0000000000099s'), 'no longer a candidate');
select pg_temp.ok((select id = 'ov-pc0000000000099s' and not hidden from find_venues('99 bottles craft beer and wine bar', 28.54, -81.38) limit 1),
  'now found first as a Crackem venue');
select add_venue(:'f_name', :'f_lat', :'f_lon', :'f_address', :'f_town', null, null) as b \gset
select pg_temp.ok(((:'b'::jsonb)->>'existing')::boolean and (:'b'::jsonb)->>'venue_id' = 'ov-pc0000000000099s', 'adding it again opens it');
select add_venue('99 Bottles', 33.69, -78.89, null, null, null, null) as m \gset
select pg_temp.ok((select website = 'https://99.example' and instagram_handle = 'ninetynine' from venues where id = (:'m'::jsonb)->>'venue_id'),
  'website and Instagram come with it');
select add_venue('Brand New Spot', 27.3381, -82.5411, null, null, null, null) as c \gset
select pg_temp.ok(((:'c'::jsonb)->>'existing')::boolean, '"I''m here now" with no place behind it keeps the 60 m rule');

\echo -- monthly reload
select load_place_candidates('[{"id":"ov-pc00000000spill","overture_id":"pc-spill","name":"Spill","full_name":"Spill Wine and Craft Beer Bar","category":"bar","address":"Winter Springs","town":"Winter Springs","state":"FL","website":"","instagram":"","lat":28.69,"lon":-81.27},
                               {"id":"ov-pc0000000000099s","overture_id":"pc-99s","name":"99 Bottles","full_name":"99 Bottles","category":"restaurant","address":"","town":"Sarasota","state":"FL","website":"","instagram":"","lat":27.3381,"lon":-82.5414}]'::jsonb, 'test-2') as n \gset
select pg_temp.ok(:'n' = 1, 'a place already a venue isn''t loaded again');
select finish_place_candidates('test-2') as f \gset
select pg_temp.ok((select array_agg(id) from place_candidates) = array['ov-pc00000000spill'], 'places gone from the release are dropped: ' || :'f');
\echo ALL PASSED
rollback;
