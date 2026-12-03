\set ON_ERROR_STOP 1
\echo opens: Monday after the first Sat+Sun of December
select y, year_review_opens(y), to_char(year_review_opens(y), 'Dy') from (values (2025),(2026),(2027),(2028),(2030)) t(y);
insert into admins (user_id) values ('22222222-2222-2222-2222-222222222222') on conflict do nothing;
delete from checkins where user_id = '11111111-1111-1111-1111-111111111111';
insert into checkins (user_id, venue_id, status, confirmed_at, method) values
 ('11111111-1111-1111-1111-111111111111','kc1','confirmed','2025-06-01 20:00-04','tap'),
 ('11111111-1111-1111-1111-111111111111','kc1','confirmed','2026-03-06 20:00-05','tap'),
 ('11111111-1111-1111-1111-111111111111','kc1','confirmed','2026-03-13 20:00-04','tap'),
 ('11111111-1111-1111-1111-111111111111','kc1','confirmed','2026-05-15 20:00-04','tap'),
 ('11111111-1111-1111-1111-111111111111','kc2','confirmed','2026-01-02 19:00-05','tap'),
 ('11111111-1111-1111-1111-111111111111','ipb','confirmed','2026-03-20 19:00-04','auto'),
 ('11111111-1111-1111-1111-111111111111','ipb','pending',null,'tap');
\echo today (Dec 3 2026) is before Dec 7: user sees nothing, admin can preview
select set_config('test.uid','11111111-1111-1111-1111-111111111111', false);
select year_review_year(), year_in_review() is null as hidden_for_user;
select set_config('test.uid','22222222-2222-2222-2222-222222222222', false);
select (year_in_review(2026) ? 'top') as admin_sees;
\echo the 2026 numbers for one user
update admins set user_id = '11111111-1111-1111-1111-111111111111' where user_id = '22222222-2222-2222-2222-222222222222';
select set_config('test.uid','11111111-1111-1111-1111-111111111111', false);
select year_in_review(2026) - 'top' - 'first' as totals;
select jsonb_path_query(year_in_review(2026), '$.top[*]') - 'last_at' as top;
select year_in_review(2026)->'first'->>'name' as first;
delete from admins where user_id = '11111111-1111-1111-1111-111111111111';
