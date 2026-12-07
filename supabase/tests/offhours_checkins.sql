\set ON_ERROR_STOP 1
-- Venue oh1 is open only Mondays 03:00-03:01 local, so test check-ins are all off-hours; oh2 has no hours.
insert into venues (id, market_id, name, location, hours, hours_source) values
  ('oh1','orlando','Night Owl Brewing', st_setsrid(st_makepoint(-81.36,28.60),4326)::geography, '{"mon":[["03:00","03:01"]]}', 'brewery'),
  ('oh2','orlando','No Hours Brewing', st_setsrid(st_makepoint(-81.36,28.60),4326)::geography, null, null)
on conflict (id) do update set hours = excluded.hours, hours_source = excluded.hours_source;
delete from checkins where venue_id in ('oh1','oh2');
insert into checkins (user_id, venue_id, status, dwell_from, confirmed_at)
select u, v, 'confirmed', now() - make_interval(hours => k * 30), now() - make_interval(hours => k * 30)
  from (values ('44444444-4444-4444-4444-444444444444'::uuid, 'oh1', 3), ('22222222-2222-2222-2222-222222222222'::uuid, 'oh1', 2),
               ('44444444-4444-4444-4444-444444444444'::uuid, 'oh2', 4)) t(u, v, times),
       generate_series(1, times) k;
\echo plain user refused
select set_config('test.uid','44444444-4444-4444-4444-444444444444', false);
\set ON_ERROR_STOP 0
select admin_offhours_checkins(90);
\set ON_ERROR_STOP 1
\echo staff: one flag (4444 at oh1, 3 times); 2222 (2 times) and oh2 (no hours) not flagged
select set_config('test.uid','22222222-2222-2222-2222-222222222222', false);
select f->>'venue_id' venue, f->>'count' n, f->>'others_here' others, jsonb_array_length(f->'recent') recent
  from jsonb_array_elements(admin_offhours_checkins(90)->'flags') f where f->>'venue_id' in ('oh1','oh2');
select admin_offhours_checkins(90)->'venues' as venues_3plus_people;
\echo a check-in during open hours does not count
update venues set hours = '{"mon":[["00:00","23:59"]],"tue":[["00:00","23:59"]],"wed":[["00:00","23:59"]],"thu":[["00:00","23:59"]],"fri":[["00:00","23:59"]],"sat":[["00:00","23:59"]],"sun":[["00:00","23:59"]]}' where id = 'oh1';
select count(*) as flags_when_open from jsonb_array_elements(admin_offhours_checkins(90)->'flags') f where f->>'venue_id' = 'oh1';
