\set ON_ERROR_STOP 1
insert into markets (id, name, tz) values ('us-central','US Central','America/Chicago') on conflict do nothing;
insert into venues (id, market_id, name, location) values
 ('kc1','us-central','KC One', st_setsrid(st_makepoint(-94.58,39.10),4326)::geography),
 ('kc2','us-central','KC Two', st_setsrid(st_makepoint(-94.60,39.05),4326)::geography),
 ('stl','us-central','St Louis', st_setsrid(st_makepoint(-90.20,38.63),4326)::geography),
 ('kcx','us-central','No pin', null) on conflict do nothing;
select set_config('test.uid','11111111-1111-1111-1111-111111111111', false);
insert into checkins (user_id, venue_id, status, confirmed_at, method) values ('11111111-1111-1111-1111-111111111111','kc2','confirmed',now(),'tap');
\echo kc1 nearby: 1 of 2; no pin: 0; orlando venue counts the city
select * from venue_progress('kc1');
select * from venue_progress('kcx');
select scope, total > 0 as has from venue_progress('ipb');
