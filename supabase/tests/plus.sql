-- Run after incentives.sql on the scratch DB (with the pg_net stub: net.http_get records into net.gets).
\set ON_ERROR_STOP 1
select set_stripe_key('rk_test_x');
insert into auth.users values ('33333333-3333-3333-3333-333333333333','member@example.com') on conflict do nothing;
insert into flag_users values ('brewery_incentives','33333333-3333-3333-3333-333333333333') on conflict do nothing;
select set_config('test.uid','99999999-9999-9999-9999-999999999999', false);
select admin_set_incentive('ipb', 'Free taster', null, 7);
select id as inc from venue_incentives where venue_id = 'ipb' \gset
select st_y(location::geometry) lat, st_x(location::geometry) lon from venues where id = 'ipb' \gset
\echo 1 state: ipb is in an approved state
select venue_state('ipb'), incentive_state_ok('ipb'), state, state_ok from admin_get_incentive('ipb');
\echo 2 not a member yet: sees the incentive, cannot redeem
select set_config('test.uid','33333333-3333-3333-3333-333333333333', false);
select count(*) as shown from incentive_status(array['ipb']);
select redeem_incentive(:inc, :lat, :lon) ->> 'reason' as reason;
select arrival_incentive('ipb') as arrival;
\echo 3 refresh asks Stripe by email; answer arrives; now Plus
select plus_refresh();
select url, params->>'email' email, headers->>'Authorization' auth from net.gets order by id desc limit 1;
select plus_status() ->> 'pending' as pending_before;
insert into net._http_response values ((select max(id) from net.gets), 200,
 '{"data":[{"id":"cus_1","subscriptions":{"data":[
   {"id":"sub_old","status":"canceled","current_period_end":1700000000},
   {"id":"sub_1","status":"active","items":{"data":[{"current_period_end":' || extract(epoch from now() + interval '20 days')::bigint || ',"price":{"id":"price_plus"}}]}}]}}]}');
select plus_status() ->> 'plus' as plus, plus_status() ->> 'status' as status;
select stripe_customer, stripe_subscription, round(extract(epoch from valid_until - now())/86400) days from plus_members;
select redeem_incentive(:inc, :lat, :lon) ->> 'ok' as can_redeem;
select arrival_incentive('ipb') ->> 'title' as arrival;
\echo 4 price filter excludes other products
insert into app_config values ('plus_price_ids', 'price_other') on conflict (key) do update set value = excluded.value;
select plus_refresh() is not null;
update plus_members set checked_at = now() - interval '10 seconds' where pending_request is not null;
select plus_refresh();
insert into net._http_response values ((select max(id) from net.gets), 200,
 '{"data":[{"id":"cus_1","subscriptions":{"data":[{"id":"sub_1","status":"active","current_period_end":' || extract(epoch from now() + interval '20 days')::bigint || ',"items":{"data":[{"price":{"id":"price_plus"}}]}}]}}]}');
select plus_status() ->> 'plus' as plus_other_price;
delete from app_config where key = 'plus_price_ids';
\echo 5 Stripe error keeps the last answer
update plus_members set status='active', valid_until = now() + interval '5 days', checked_at = now() - interval '1 hour', pending_request = null;
select plus_refresh();
insert into net._http_response values ((select max(id) from net.gets), 401, '{"error":{"message":"bad key"}}');
select plus_status() ->> 'plus' as still_plus;
\echo 6 unapproved state hides it
update venues set state = 'GA' where id = 'ipb';
select count(*) as shown_ga from incentive_status(array['ipb']);
update venues set state = null where id = 'ipb';
\echo 7 delete account cancels the subscription
update plus_members set stripe_subscription = 'sub_1';
select delete_my_account();
select url from net.gets order by id desc limit 1;
select count(*) as users_left from auth.users where id = '33333333-3333-3333-3333-333333333333';
