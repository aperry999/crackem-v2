-- Tests for 20270123000000_dc_pilot_visits.sql (scratch DB, net.http_post logs to net.calls).
\set ON_ERROR_STOP 1
insert into markets (id, name, center, tz) values ('orlando','Orlando', st_setsrid(st_makepoint(-81.38,28.54),4326)::geography, 'America/New_York') on conflict do nothing;
insert into venues (id, market_id, name, location) values ('toll-road','orlando','Toll Road', st_setsrid(st_makepoint(-81.55,28.57),4326)::geography) on conflict do nothing;
truncate dc_pilot_signups, dc_pilot_attempts, dc_pilot_events; delete from net.calls;
select set_config('request.headers', '{"x-forwarded-for": "203.0.113.9"}', false);
set role anon;
\echo 1. visits: repeats from one phone within 30 min count once; junk ignored
select dc_pilot_track('visitorAAAA1', 'visit', 'tollroad'), dc_pilot_track('visitorAAAA1', 'visit', 'tollroad'),
       dc_pilot_track('visitorBBBB2', 'visit', 'tollroad'), dc_pilot_track('visitorCCCC3', 'visit', 'direct'),
       dc_pilot_track('x', 'visit', 'tollroad'), dc_pilot_track('visitorDDDD4', 'hack', 'tollroad');
select dc_pilot_track('visitorAAAA1', 'form_start', 'tollroad'), dc_pilot_track('visitorBBBB2', 'form_start', 'TollRoad');
reset role;
select event, source, count(*) from dc_pilot_events group by 1, 2 order by 1, 2;
\echo 2. a signup emails Aubrey right away (plus the player confirmation)
set role anon;
select dc_pilot_signup('Maria', 'Lopez', 'maria@example.com', 'ios', true, true, 'tollroad');
select dc_pilot_signup('Maria', 'Lopez', 'maria@example.com', 'ios', true, true, 'tollroad');
reset role;
select body->'personalizations'->0->'to'->0->>'email' to_addr, body->>'subject' subject from net.calls order by id;
select body->'content'->0->>'value' as alert_body from net.calls where body->>'subject' like 'Liebation signup:%';
\echo 3. funnel and daily summary
select dc_pilot_funnel(dc_today_eastern());
delete from net.calls;
select dc_pilot_daily_summary();
select body->>'subject' subject, body->'content'->0->>'value' as summary from net.calls;
\echo 4. no activity today -> no summary
delete from net.calls; truncate dc_pilot_events; delete from dc_pilot_signups;
select dc_pilot_daily_summary();
select count(*) as emails from net.calls;
\echo 5. admin data includes the funnel; anon cannot read events
select (dc_pilot_admin_data() ? 'funnel_today') and (dc_pilot_admin_data() ? 'funnel_all') as has_funnel;
set role anon;
\set ON_ERROR_STOP 0
select count(*) from dc_pilot_events;
select dc_pilot_funnel(now());
