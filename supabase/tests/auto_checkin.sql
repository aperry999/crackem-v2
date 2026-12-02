-- Scenario test for automatic check-ins. Run against a scratch DB with all migrations applied
-- (auth.uid() stubbed to read the test.uid setting).
\set ON_ERROR_STOP 1
insert into markets (id, name, center, tz) values ('orlando','Orlando', st_setsrid(st_makepoint(-81.38,28.54),4326)::geography, 'America/New_York');
insert into venues (id, market_id, name, location) values ('ipb','orlando','Ivanhoe', st_setsrid(st_makepoint(-81.3700,28.5600),4326)::geography),
 ('tac','orlando','Tactical', st_setsrid(st_makepoint(-81.3500,28.5500),4326)::geography),
 ('tr','orlando','Toll Road', st_setsrid(st_makepoint(-81.3300,28.5300),4326)::geography);
insert into auth.users values ('11111111-1111-1111-1111-111111111111','a@x');
select set_config('test.uid','11111111-1111-1111-1111-111111111111', false);
\echo 1 auto with no arrival -> no_arrival
select auto_check_in('ipb', 28.56, -81.37);
\echo 2 arrived 5 min ago -> not_yet, no row created
select record_arrival('ipb', 28.56, -81.37, now() - interval '5 minutes');
select auto_check_in('ipb', 28.56, -81.37)->>'reason' as reason, (select count(*) from checkins) as rows;
\echo 3 arrived 16 min ago -> auto confirmed, venue name
update arrivals set arrived_at = now() - interval '16 minutes';
select auto_check_in('ipb', 28.56, -81.37) - 'reward_grant_id';
select method, status from checkins;
\echo 4 again -> already, leaving does not double up
select auto_check_in('ipb', 28.56, -81.37)->>'reason';
select record_departure('ipb');
\echo 5 tac: tapped (pending), auto at 16 min confirms the same row
select record_arrival('tac', 28.55, -81.35, now() - interval '2 minutes');
select check_in('tac', 28.55, -81.35)->>'pending' as pending;
update arrivals set arrived_at = now() - interval '16 minutes' where venue_id='tac';
select auto_check_in('tac', 28.55, -81.35)->>'ok';
select venue_id, method, status from checkins where venue_id='tac';
\echo 6 auto far away -> too_far
select auto_check_in('tr', 28.60, -81.33)->>'reason';
\echo 7 tr: stayed 10 min then left -> no check-in
select record_arrival('tr', 28.53, -81.33, now() - interval '10 minutes');
select record_departure('tr');
\echo 8 tr: stayed 40 min then left -> departure check-in
delete from arrivals where venue_id='tr';
select record_arrival('tr', 28.53, -81.33, now() - interval '40 minutes');
select (record_departure('tr') - 'reward_grant_id' - 'checkin_id');
select venue_id, method, status, round(extract(epoch from confirmed_at - dwell_from)/60) as mins from checkins where venue_id='tr';
\echo 9 city progress counts all three
select * from city_progress('orlando');
