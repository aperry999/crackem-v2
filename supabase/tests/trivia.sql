\set ON_ERROR_STOP 1
-- needs earlier tests: user 2222 admin, 4444 plain, venue sp1 (orlando, 28.60,-81.36)
insert into auth.users values ('44444444-4444-4444-4444-444444444444','d@x') on conflict do nothing;
insert into admins (user_id) values ('22222222-2222-2222-2222-222222222222') on conflict do nothing;
insert into flag_users (key, user_id) values ('trivia','22222222-2222-2222-2222-222222222222') on conflict do nothing;
insert into venues (id, market_id, name, location) values ('sp1','orlando','Spin Brewing', st_setsrid(st_makepoint(-81.36,28.60),4326)::geography) on conflict do nothing;
delete from trivia_rounds; delete from trivia_questions;
select set_config('test.uid','22222222-2222-2222-2222-222222222222', false);
\echo load 12 questions for this week as staff
select trivia_load_questions((select jsonb_agg(jsonb_build_object('week_of', trivia_week('sp1'), 'category','Beer',
  'question','Q'||g, 'correct','right'||g, 'wrong', jsonb_build_array('w1','w2','w3'))) from generate_series(1,12) g))->>'loaded' as loaded;
\echo not checked in yet
select trivia_status('sp1')->>'checked_in' as checked_in, trivia_start('sp1', 28.60, -81.36)->>'reason' as reason;
insert into checkins (user_id, venue_id, location, status, dwell_from) values ('22222222-2222-2222-2222-222222222222','sp1', st_setsrid(st_makepoint(-81.36,28.60),4326)::geography, 'pending', now());
\echo timer running: too far refused, then a round starts, second start refused
select trivia_start('sp1', 28.0, -81.0)->>'reason' as far;
select (trivia_start('sp1', 28.60, -81.36)->>'ok') as ok;
select trivia_start('sp1', 28.60, -81.36)->>'reason' as again;
\echo play: answer all 10 right at once
do $$ declare rid bigint; q jsonb; k int; begin
  select id into rid from trivia_rounds limit 1;
  for k in 1..10 loop
    q := trivia_next(rid);
    if q->'options' <> 'null'::jsonb or (q->>'read_ms')::int < 2900 then raise exception 'read-first expected: %', q; end if;
    -- skip the 3 s read (now() is fixed inside a transaction)
    update trivia_answers set served_at = served_at - interval '3 seconds' where round_id = rid and n = (q->>'n')::int;
    q := trivia_next(rid);
    if jsonb_array_length(q->'options') <> 4 then raise exception 'options expected: %', q; end if;
    perform trivia_answer(rid, (q->>'n')::int, (select right_index from trivia_answers where round_id = rid and n = (q->>'n')::int));
  end loop;
end $$;
select score, correct, finished_at is not null as finished from trivia_rounds;
select trivia_result((select id from trivia_rounds limit 1)) - 'city' as result;
\echo five other players so the taproom is ranked
insert into auth.users select ('aaaaaaaa-0000-0000-0000-00000000000'||g)::uuid, 'p'||g||'@x' from generate_series(1,5) g on conflict do nothing;
insert into trivia_rounds (user_id, venue_id, city_key, week_of, play_day, score, correct)
select ('aaaaaaaa-0000-0000-0000-00000000000'||g)::uuid, 'sp1', 'orlando', trivia_week('sp1'), trivia_day('sp1'), 900 + g*10, 7 from generate_series(1,5) g;
select trivia_status('sp1') - 'week_of' - 'champ' as status;
select jsonb_array_length(trivia_board('sp1')->'top') as top_n, trivia_board('sp1')->'me' as me, trivia_board('sp1')->'standings'->0->>'rank' as rank;
\echo names: hidden shows as Crackem player
select trivia_set_name('Aubrey Perry', false); select trivia_label('22222222-2222-2222-2222-222222222222') as label;
select trivia_set_name(null, true); select trivia_board('sp1')->'top'->0->>'name' as top_name;
\echo plain user: flag off, nothing
select set_config('test.uid','44444444-4444-4444-4444-444444444444', false);
select trivia_status('sp1') is null as hidden;
\set ON_ERROR_STOP 0
select trivia_load_questions('[]'::jsonb);
\set ON_ERROR_STOP 1
\echo public TV
select trivia_tv('sp1')->>'players' as players, jsonb_array_length(trivia_tv('sp1')->'top') as top_n;
\echo day and week math: 3 am Tuesday local is still Monday, Monday 3 am is last week
select trivia_day('sp1', '2026-12-08 08:00+00') as tue_3am_day, trivia_week('sp1', '2026-12-07 08:00+00') as mon_3am_week, trivia_week('sp1', '2026-12-07 09:30+00') as mon_430_week;
