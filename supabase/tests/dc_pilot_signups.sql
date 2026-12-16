-- Tests for 20270121000000_dc_pilot_signups.sql on a scratch DB (auth.uid() reads test.uid,
-- net.http_post stubbed to log into net.calls, a sendgrid_api_key in vault).
\set ON_ERROR_STOP 1
insert into markets (id, name, center, tz) values ('orlando','Orlando', st_setsrid(st_makepoint(-81.38,28.54),4326)::geography, 'America/New_York') on conflict do nothing;
insert into venues (id, market_id, name, location) values ('toll-road','orlando','Toll Road Brewing Company', st_setsrid(st_makepoint(-81.55,28.57),4326)::geography) on conflict do nothing;
select set_config('request.headers', '{"x-forwarded-for": "203.0.113.7, 10.0.0.1"}', false);
truncate dc_pilot_signups, dc_pilot_attempts; delete from net.calls;

\echo 1. valid signup
select dc_pilot_signup(' Maria ', 'Lopez', ' Maria@Example.COM ', 'ios', true, true, 'tollroad');
select first_name, email, phone_type, source, venue_id, status from dc_pilot_signups;
select count(*) as emails, (select body->>'subject' from net.calls) subj,
       (select body->'personalizations'->0->'to'->0->>'email' from net.calls) to_addr,
       (select position('your iPhone' in body->'content'->0->>'value') > 0 from net.calls) says_iphone,
       (select position('TestFlight' in body->'content'->0->>'value') > 0 from net.calls) has_testflight,
       (select body->'headers'->>'List-Unsubscribe' like '<https://crackem.us/liebation/unsubscribe?t=%' from net.calls) unsub_header
  from net.calls;

\echo 2. duplicate (case and spaces) -> ok, no new row, no new email
select dc_pilot_signup('Maria', 'L', 'maria@example.com  ', 'android', true, true, 'direct');
select (select count(*) from dc_pilot_signups) rows, (select count(*) from net.calls) emails;

\echo 3. invalid fields
select dc_pilot_signup('', ' ', 'nope', 'blackberry', false, null, 'x');
select dc_pilot_signup('A', 'B', 'a@b', 'android', true, true, null);

\echo 4. honeypot -> ok, nothing saved
select dc_pilot_signup('Bot', 'Bot', 'bot@spam.com', 'android', true, true, 'tollroad', 'http://spam');
select count(*) rows from dc_pilot_signups where email = 'bot@spam.com';

\echo 5. android + TestFlight set -> no TestFlight for Android, yes for a new iPhone signup; source sanitised
update dc_pilot_settings set value = 'https://testflight.apple.com/join/TEST123' where key = 'testflight_url';
select dc_pilot_signup('Sam', 'Lee', 'sam@example.com', 'android', true, true, 'Toll Road!<x>');
select dc_pilot_signup('Ivy', 'Kim', 'ivy@example.com', 'ios', true, true, '');
select c.body->'personalizations'->0->'to'->0->>'email' as to_addr,
       position('TestFlight' in c.body->'content'->0->>'value') > 0 as has_testflight
  from net.calls c order by c.id;
select email, source from dc_pilot_signups order by created_at;

\echo 6. rate limit: 20 tries per IP per 10 minutes (6 already used above, so 14 of 20 succeed); another IP still fine
select count(*) filter (where (dc_pilot_signup('R', 'L', 'r' || g || '@example.com', 'ios', true, true, 'x'))->>'ok' = 'true') ok_count
  from generate_series(1, 20) g;
select set_config('request.headers', '{"x-forwarded-for": "198.51.100.9"}', false);
select dc_pilot_signup('Other', 'IP', 'other@example.com', 'ios', true, true, 'x');

\echo 7. unsubscribe
select dc_pilot_unsubscribe((select unsubscribe_token::text from dc_pilot_signups where email = 'maria@example.com'));
select dc_pilot_unsubscribe('not-a-token');
select email, unsubscribed_at is not null as unsubscribed from dc_pilot_signups where email = 'maria@example.com';

\echo 8. anon users cannot read or write the table
set role anon;
\set ON_ERROR_STOP 0
select count(*) from dc_pilot_signups;
insert into dc_pilot_signups (first_name, last_name, email, phone_type, is_21, email_consent) values ('a','b','c@d.com','ios',true,true);
select dc_pilot_admin();
reset role;

\echo 9. admin list: non-admin refused, admin gets counts
insert into auth.users values ('22222222-2222-2222-2222-222222222222', 'aubrey@x') on conflict do nothing;
select set_config('test.uid', '22222222-2222-2222-2222-222222222222', false);
select dc_pilot_admin();
insert into admins (user_id) values ('22222222-2222-2222-2222-222222222222') on conflict do nothing;
\set ON_ERROR_STOP 1
select r->'total' total, r->'by_phone' by_phone, r->'by_status' by_status, r->'unsubscribed' unsub,
       jsonb_array_length(r->'rows') n_rows, r->'rows'->0->>'email' newest
  from (select dc_pilot_admin() r) x;
