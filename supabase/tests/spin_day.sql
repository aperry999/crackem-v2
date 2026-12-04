\set ON_ERROR_STOP 1
-- needs admins/flags from earlier tests; user 4444 is a plain user, 2222 an admin
insert into auth.users values ('44444444-4444-4444-4444-444444444444','d@x') on conflict do nothing;
insert into admins (user_id) values ('22222222-2222-2222-2222-222222222222') on conflict do nothing;
insert into flag_users (key, user_id) values ('spin_day','22222222-2222-2222-2222-222222222222') on conflict do nothing;
insert into venues (id, market_id, name, location) values ('sp1','orlando','Spin Brewing', st_setsrid(st_makepoint(-81.36,28.60),4326)::geography) on conflict do nothing;
select set_config('test.uid','22222222-2222-2222-2222-222222222222', false);
select admin_set_spin('sp1', true, (extract(dow from venue_local_date('sp1'))::int + 1) % 7,
  '[{"label":"A","weight":1},{"label":"B","weight":1},{"label":"None","weight":1,"no_prize":true}]')->>'ok' as set_ok;
\echo admin: not the day but can spin; too far refused; at the brewery spins once
select spin_status('sp1')->>'is_day' as is_day, spin_status('sp1')->>'can_spin' as can_spin;
select spin_wheel('sp1', 28.0, -81.0)->>'reason' as far;
select (spin_wheel('sp1', 28.60, -81.36)) ? 'label' as spun;
select spin_wheel('sp1', 28.60, -81.36)->>'reason' as again;
select spin_status('sp1')->'result'->>'label' is not null as has_result;
\echo redeem (if a prize) works once
select case when r.is_prize then (redeem_spin(r.id)->>'ok') || '/' || (redeem_spin(r.id)->>'reason') else 'no prize' end from spin_results r where venue_id='sp1';
\echo plain user: flag off -> nothing
select set_config('test.uid','44444444-4444-4444-4444-444444444444', false);
select spin_status('sp1') is null as hidden, spin_wheel('sp1', 28.60, -81.36)->>'reason' as reason;
\echo flag on for them, not the day -> not_today
insert into flag_users (key, user_id) values ('spin_day','44444444-4444-4444-4444-444444444444');
select spin_status('sp1')->>'can_spin' as can, spin_wheel('sp1', 28.60, -81.36)->>'reason' as reason;
\echo staff reset: plain user refused; admin clears own spin and can spin again
\set ON_ERROR_STOP 0
select set_config('test.uid','44444444-4444-4444-4444-444444444444', false);
select reset_my_spin('sp1') as plain_reset;
\set ON_ERROR_STOP 1
select set_config('test.uid','22222222-2222-2222-2222-222222222222', false);
select count(*) as before from spin_results where venue_id='sp1' and user_id='22222222-2222-2222-2222-222222222222';
select reset_my_spin('sp1') as reset;
select spin_status('sp1')->>'can_spin' as can_spin;
select (spin_wheel('sp1', 28.60, -81.36)) ? 'label' as spun_again;
\set ON_ERROR_STOP 1
