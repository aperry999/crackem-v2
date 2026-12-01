-- Scenario test for dwell check-ins. Run against a scratch DB with all migrations applied
-- (auth.uid() stubbed to read the test.uid setting).
\set ON_ERROR_STOP 1
insert into markets (id, name, center, tz) values ('orlando','Orlando', st_setsrid(st_makepoint(-81.38,28.54),4326)::geography, 'America/New_York');
insert into venues (id, market_id, name, location) values ('ipb','orlando','Ivanhoe', st_setsrid(st_makepoint(-81.3700,28.5600),4326)::geography),
 ('tac','orlando','Tactical', st_setsrid(st_makepoint(-81.3500,28.5500),4326)::geography);
insert into auth.users values ('11111111-1111-1111-1111-111111111111','a@x');
select set_config('test.uid','11111111-1111-1111-1111-111111111111', false);
\echo 1 mocked
select check_in('ipb', 28.5600, -81.3700, true);
\echo 2 too far
select check_in('ipb', 28.5700, -81.3700);
\echo 3 no arrival -> pending
select check_in('ipb', 28.5601, -81.3700);
\echo 4 confirm too early
select confirm_check_in((select max(id) from checkins), 28.5600, -81.3700);
\echo 5 age the timer 16 min, confirm
update checkins set dwell_from = now() - interval '16 minutes', created_at = now() - interval '16 minutes';
select confirm_check_in((select max(id) from checkins), 28.5600, -81.3700);
\echo 6 again same venue -> already
select check_in('ipb', 28.5600, -81.3700);
\echo 7 arrival 30 min ago at tac -> instant
select record_arrival('tac', 28.5500, -81.3500, now() - interval '30 minutes');
select check_in('tac', 28.5500, -81.3500);
\echo 8 city progress
select * from city_progress('orlando');
\echo 9 stale arrival rejected, geofence list
select record_arrival('ipb', 28.56, -81.37, now() - interval '2 hours');
select * from geofence_venues(28.55, -81.36);
\echo 10 arrival 5 min ago then pending credits it
delete from checkins; 
select record_arrival('ipb', 28.56, -81.37, now() - interval '5 minutes');
select check_in('ipb', 28.5600, -81.3700);
