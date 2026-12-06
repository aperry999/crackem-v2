\set ON_ERROR_STOP 1
-- run after spin_day.sql: sp1 exists, user 4444 has the flag, 2222 is an admin
select set_config('test.uid','22222222-2222-2222-2222-222222222222', false);
\echo days text
select spin_days_text('{2}') a, spin_days_text('{5,2}') b, spin_days_text('{1,3,5}') c, spin_days_text('{0,1,2,3,4,5,6}') d;
\echo pick today + another day; old row was migrated to an array
select admin_set_spin_days('sp1', true, array[(extract(dow from venue_local_date('sp1'))::int + 3) % 7, extract(dow from venue_local_date('sp1'))::int],
  '[{"label":"A","weight":1},{"label":"B","weight":1},{"label":"None","weight":1,"no_prize":true}]')->>'ok' as set_ok;
select cardinality(spin_days) n, spin_dow = spin_days[1] as dow_synced from venue_spins where venue_id='sp1';
select admin_get_spin('sp1')->'spin_days' as days;
\echo plain user on a picked day: shown, can spin
select set_config('test.uid','44444444-4444-4444-4444-444444444444', false);
delete from spin_results where user_id='44444444-4444-4444-4444-444444444444';
select spin_status('sp1')->>'is_day' is_day, spin_status('sp1')->>'can_spin' can_spin, spin_status('sp1')->>'days' days;
select (spin_wheel('sp1', 28.60, -81.36)) ? 'label' as spun;
\echo after spinning today the result still shows
select spin_status('sp1')->'result' is not null as has_result;
\echo not a picked day: hidden for a plain user, refused to spin; still shown to staff
delete from spin_results where user_id='44444444-4444-4444-4444-444444444444';
select set_config('test.uid','22222222-2222-2222-2222-222222222222', false);
select admin_set_spin_days('sp1', true, array[(extract(dow from venue_local_date('sp1'))::int + 1) % 7, (extract(dow from venue_local_date('sp1'))::int + 2) % 7],
  '[{"label":"A","weight":1},{"label":"B","weight":1},{"label":"None","weight":1,"no_prize":true}]')->>'ok' as set_ok;
select spin_status('sp1')->>'is_day' as staff_is_day, spin_status('sp1')->>'can_spin' as staff_can;
select set_config('test.uid','44444444-4444-4444-4444-444444444444', false);
select spin_status('sp1') is null as hidden, spin_wheel('sp1', 28.60, -81.36)->>'reason' as reason;
\echo old one-day setter still works
select set_config('test.uid','22222222-2222-2222-2222-222222222222', false);
select admin_set_spin('sp1', true, 4, '[{"label":"A","weight":1},{"label":"B","weight":1},{"label":"C","weight":1}]')->>'ok' as old_ok;
select spin_days, spin_dow from venue_spins where venue_id='sp1';
