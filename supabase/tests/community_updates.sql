-- Scenario test for Suggest an update and Add a brewery. Scratch DB, all migrations applied,
-- auth.uid() stubbed to read the test.uid setting.
\set ON_ERROR_STOP 1
insert into markets (id, name, center, tz, country) values ('orlando','Orlando', st_setsrid(st_makepoint(-81.38,28.54),4326)::geography, 'America/New_York','US') on conflict (id) do update set center = excluded.center;
insert into venues (id, market_id, name, location, hours, group_fit) values
 ('ipb','orlando','Ivanhoe Park', st_setsrid(st_makepoint(-81.3700,28.5600),4326)::geography, '{"mon":[["12:00","22:00"]]}', '{"dogs":{"value":"not_allowed"},"na_beer":{"value":"yes"}}'),
 ('cg','orlando','Hidden Brewing', st_setsrid(st_makepoint(-81.3000,28.5000),4326)::geography, null, '{}');
update venues set status = 'city_guide' where id = 'cg';
insert into auth.users values ('11111111-1111-1111-1111-111111111111','a@x'),('22222222-2222-2222-2222-222222222222','b@x'),('33333333-3333-3333-3333-333333333333','c@x') on conflict do nothing;
select set_config('test.uid','11111111-1111-1111-1111-111111111111', false);
\echo 1 one closed report: still listed; a second person: hidden
select suggest_update('ipb','closed')->>'outcome';
select status from venues where id='ipb';
select set_config('test.uid','22222222-2222-2222-2222-222222222222', false);
select suggest_update('ipb','closed')->>'outcome';
select status from venues where id='ipb';
update venues set status='active' where id='ipb';
\echo 2 hours right / wrong
select suggest_update('ipb','hours_wrong', null, 'Closes at 10 on Mondays')->>'outcome';
select hours_disputed_at is not null as disputed from venues where id='ipb';
select suggest_update('ipb','hours_right')->>'outcome';
select hours_confirmed_at is not null as confirmed, hours_disputed_at is null as cleared from venues where id='ipb';
\echo 3 dogs: one says welcome (no change), two say welcome -> applied over extraction, survives nightly reload
select suggest_update('ipb','dogs','welcome')->>'outcome';
select set_config('test.uid','33333333-3333-3333-3333-333333333333', false);
select suggest_update('ipb','dogs','welcome')->>'outcome';
update venues set group_fit = '{"dogs":{"value":"not_allowed"},"na_beer":{"value":"yes"}}' where id='ipb';  -- nightly load
select group_fit->'dogs'->>'value' as dogs, group_fit->'na_beer'->>'value' as na from venues where id='ipb';
\echo 4 kids until 19:00 by two people
select suggest_update('ipb','kids','until 19:00')->>'outcome';
select set_config('test.uid','22222222-2222-2222-2222-222222222222', false);
select suggest_update('ipb','kids','until 19:00')->>'outcome';
select group_fit->'kids' as kids from venues where id='ipb';
\echo 5 bad value rejected
do $$ begin perform suggest_update('ipb','dogs','maybe'); raise exception 'should fail'; exception when others then if sqlerrm = 'should fail' then raise; end if; end $$;
\echo 6 find and add
select id, round(miles::numeric,1) from find_venues('ivanhoe', 28.55, -81.37);
select add_venue('Ivanhoe Park Brewing', 28.5601, -81.3701)->>'venue_id' as dup_of;
select add_venue('Hidden Brewing Co', 28.5005, -81.3002) - 'name' as revealed;
select status from venues where id='cg';
select add_venue('Brand New Brewing', 28.60, -81.20, '1 Main St', 'Oviedo') ->> 'existing' as existing;
select market_id, tier, added_by is not null as by_user, (select count(*) from venue_page_requests r where r.venue_id = v.id) as queued from venues v where name='Brand New Brewing';
select set_config('test.uid','33333333-3333-3333-3333-333333333333', false);
select add_venue('Seattle Brew', 47.6, -122.33)->>'ok' as ok;
select market_id from venues where name='Seattle Brew';
select add_venue('Paris Brew', 48.85, 2.35)->>'reason' as paris;
select add_venue('Brew 3', 28.7, -81.1)->>'ok', add_venue('Brew 4', 28.8, -81.0)->>'reason' as fourth;
\echo 7 find_venues also finds hidden city-guide breweries, ignoring spaces
insert into venues (id, market_id, name, status, location) values ('ov-sun','orlando','Suncreek Brewery','city_guide', st_setsrid(st_makepoint(-81.77,28.55),4326)::geography);
select id, hidden, round(lat::numeric,2) as lat from find_venues('sun creek', 28.55, -81.5);
\echo 8 map_venues: pins with open status, nearest first
select venue_id, round(lat::numeric,2), open_now is not null as has_status from map_venues(28.55, -81.37, 30) limit 3;
