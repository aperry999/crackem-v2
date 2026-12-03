-- Run after admin_edit.sql on the scratch DB.
\set ON_ERROR_STOP 1
update venues set overrides = '{}', status = 'active' where id = 'ipb';
-- Once Crackem Plus exists, redeeming needs it: make the admin a member.
do $$ begin
  if to_regclass('plus_members') is not null then
    insert into plus_members (user_id, status, valid_until) values ('99999999-9999-9999-9999-999999999999', 'active', now() + interval '30 days')
    on conflict (user_id) do update set status = 'active', valid_until = excluded.valid_until;
  end if;
end $$;
select st_y(location::geometry) lat, st_x(location::geometry) lon from venues where id = 'ipb' \gset
\echo 1 non-admin cannot set; admin sets
select set_config('test.uid','11111111-1111-1111-1111-111111111111', false);
do $$ begin perform admin_set_incentive('ipb','Free pint','',7); raise exception 'should fail'; exception when others then if sqlerrm = 'should fail' then raise; end if; end $$;
select set_config('test.uid','99999999-9999-9999-9999-999999999999', false);
select admin_set_incentive('ipb', '$1 off your first pint', 'One per visit', 7);
select id as inc from venue_incentives where venue_id = 'ipb' \gset
\echo 2 flag off: a regular user sees nothing and cannot redeem
select set_config('test.uid','11111111-1111-1111-1111-111111111111', false);
select count(*) from incentive_status(array['ipb']);
select redeem_incentive(:inc, :lat, :lon) ->> 'reason';
\echo 3 admin (flag user) sees it available, too far is refused, check then redeem
select set_config('test.uid','99999999-9999-9999-9999-999999999999', false);
select title, available_at is null as available from incentive_status(array['ipb']);
select redeem_incentive(:inc, :lat + 0.01, :lon) ->> 'reason' as far;
select redeem_incentive(:inc, :lat, :lon, true) ->> 'reason' as mocked;
select redeem_incentive(:inc, :lat, :lon) ->> 'committed' as checked_only;
select count(*) from incentive_redemptions;
select (redeem_incentive(:inc, :lat, :lon, false, true) ->> 'committed') as redeemed;
\echo 4 now resting for 7 days
select redeem_incentive(:inc, :lat, :lon, false, true) ->> 'reason' as again;
select round(extract(epoch from available_at - now()) / 86400) as days_left from incentive_status(array['ipb']);
\echo 5 after 7 days it is back
update incentive_redemptions set redeemed_at = now() - interval '7 days 1 minute';
select available_at is null as available from incentive_status(array['ipb']);
\echo 6 turning it off hides it
select admin_set_incentive('ipb', '', null, null);
select count(*) from incentive_status(array['ipb']);
select title, active from admin_get_incentive('ipb');
\echo 7 redeeming checks you in with no wait; arrival_incentive
select admin_set_incentive('ipb', 'Free taster', null, 7);
delete from incentive_redemptions;
delete from checkins where venue_id = 'ipb';
select arrival_incentive('ipb') ->> 'title' as arrival;
select (redeem_incentive(:inc, :lat, :lon, false, true) -> 'checkin' ->> 'ok') as checked_in;
select method, status from checkins where venue_id = 'ipb';
select arrival_incentive('ipb') as arrival_after;
\echo 8 already checked in: redeem does not add another
update incentive_redemptions set redeemed_at = now() - interval '8 days';
select (redeem_incentive(:inc, :lat, :lon, false, true) -> 'checkin') as checkin_again;
select count(*) from checkins where venue_id = 'ipb';
