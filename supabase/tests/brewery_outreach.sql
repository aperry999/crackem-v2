-- Scenario test for the first-check-in brewery note. Run against a scratch DB with all
-- migrations applied (auth.uid() stubbed to read the test.uid setting).
\set ON_ERROR_STOP 1
insert into markets (id, name, tz) values ('orlando','Orlando','America/New_York') on conflict (id) do nothing;
insert into markets (id, name, tz, country) values ('malaga','Málaga','Europe/Madrid','ES') on conflict (id) do update set country = 'ES';
update markets set country = 'US' where id = 'orlando';
insert into venues (id, market_id, name, location) values
 ('ipb','orlando','Ivanhoe', st_setsrid(st_makepoint(-81.37,28.56),4326)::geography),
 ('mal','malaga','La Catedral', st_setsrid(st_makepoint(-4.42,36.72),4326)::geography),
 ('ov-1','us-pacific','Seattle Brew', st_setsrid(st_makepoint(-122.33,47.6),4326)::geography),
 ('old','orlando','Old', st_setsrid(st_makepoint(-81.3,28.5),4326)::geography);
insert into auth.users values ('22222222-2222-2222-2222-222222222222','b@x') on conflict do nothing;
\echo 1 a check-in at a venue that already had confirmed check-ins is not queued
insert into checkins (user_id, venue_id, status) values ('22222222-2222-2222-2222-222222222222','old','confirmed');
delete from venue_outreach where venue_id = 'old';   -- pretend that one predates the migration
insert into checkins (user_id, venue_id, status) values ('22222222-2222-2222-2222-222222222222','old','confirmed');
select count(*) as old_queued from venue_outreach where venue_id = 'old';
\echo 2 pending check-in does not queue; confirming it does (US registry and US Overture)
insert into checkins (user_id, venue_id, status) values ('22222222-2222-2222-2222-222222222222','ipb','pending');
select count(*) as before_confirm from venue_outreach where venue_id = 'ipb';
update checkins set status = 'confirmed' where venue_id = 'ipb';
insert into checkins (user_id, venue_id, status) values ('22222222-2222-2222-2222-222222222222','ov-1','confirmed');
select venue_id from venue_outreach where venue_id in ('ipb','ov-1') order by 1;
\echo 3 Malaga is never queued
insert into checkins (user_id, venue_id, status) values ('22222222-2222-2222-2222-222222222222','mal','confirmed');
select count(*) as malaga_queued from venue_outreach where venue_id = 'mal';
\echo 4 set_admin_emails fills, lowercases, never replaces a brewery-given address
select set_admin_emails('[{"id":"ipb","email":"Info@Ivanhoe.com","source":"https://x/contact"},{"id":"ov-1","email":null,"source":null}]');
update venues set admin_email = 'owner@sea.com', admin_email_source = 'brewery' where id = 'ov-1';
select set_admin_emails('[{"id":"ov-1","email":"info@sea.com","source":"https://sea"}]') as replaced_brewery;
select id, admin_email, admin_email_source from venues where id in ('ipb','ov-1') order by 1;
