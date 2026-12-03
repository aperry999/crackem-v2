-- Run after community_updates.sql (orlando market) on a scratch DB with all migrations.
\set ON_ERROR_STOP 1
insert into venues (id, market_id, name, location, town) values
 ('sc','orlando','SunCreek Brewery', st_setsrid(st_makepoint(-81.70,28.40),4326)::geography, 'Clermont'),
 ('han','orlando','Hanson''s Brewing Company', st_setsrid(st_makepoint(-81.30,28.60),4326)::geography, 'Oviedo'),
 ('far','orlando','Sun King Brewing', st_setsrid(st_makepoint(-86.15,39.77),4326)::geography, 'Indianapolis'),
 ('gone','orlando','Sunset Brewing', st_setsrid(st_makepoint(-81.37,28.55),4326)::geography, null)
on conflict do nothing;
update venues set status = 'closed' where id = 'gone';
\echo sun creek / suncreek / SUN-CREEK / sun creek brewing co / creek sun
select string_agg(venue_id, ',') from search_venues('sun creek', 28.54, -81.38);
select string_agg(venue_id, ',') from search_venues('suncreek', 28.54, -81.38);
select string_agg(venue_id, ',') from search_venues('SUN-CREEK', 28.54, -81.38);
select string_agg(venue_id, ',') from search_venues('sun creek brewing co', 28.54, -81.38);
select string_agg(venue_id, ',') from search_venues('creek sun', null, null);
\echo hansons, sun (both suns, closest first, closed one left out), 1 letter, brewing alone
select string_agg(venue_id, ',') from search_venues('hansons', 28.54, -81.38);
select string_agg(venue_id || ':' || round(miles::numeric), ',') from search_venues('sun', 28.54, -81.38);
select count(*) from search_venues('s', 28.54, -81.38);
select count(*) > 0 as brewing_matches from search_venues('brewing', 28.54, -81.38);
