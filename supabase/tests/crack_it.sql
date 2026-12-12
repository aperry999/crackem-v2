\set ON_ERROR_STOP 1
begin;
\i supabase/migrations/20270103000000_crack_it.sql
-- scoring reference cases (repeated letters)
do $$ begin
  assert crackit_score('stout','stout') = 'HHHHH';
  assert crackit_score('lever','eerie') = 'NHNMM', crackit_score('lever','eerie');
  assert crackit_score('apple','paper') = 'NNHNM', crackit_score('apple','paper');
  assert crackit_score('abbey','babes') = 'NNHHM', crackit_score('abbey','babes');
  assert crackit_score('crane','eerie') = 'MMNMH', crackit_score('crane','eerie');
end $$;
select set_config('request.jwt.claims', '{"role":"service_role"}', true);
select crackit_load_words(array['stout','lager','crane','eerie','paper','apple','hoppy','toast','tests','ZZZZZ','abc']);
select crackit_load_puzzles(jsonb_build_array(jsonb_build_object('play_day', crackit_day(), 'answer', 'Stout'),
                                              jsonb_build_object('play_day', crackit_day() + 1, 'answer', 'crane')));
select play_day = crackit_day() today, puzzle_no, answer from crackit_puzzles order by play_day;
select set_config('request.jwt.claims', '', true);
insert into markets (id, name, tz) values ('ck', 'CK', 'America/New_York') on conflict do nothing;
insert into venues (id, market_id, name, status, tier, location) values
  ('ck-a', 'ck', 'Crack A', 'active', 'listed', 'SRID=4326;POINT(-81.36 28.54)'),
  ('ck-b', 'ck', 'Crack B', 'active', 'listed', 'SRID=4326;POINT(-81.30 28.50)');
insert into flags (key, enabled) values ('crack_it', false) on conflict (key) do update set enabled = false;
delete from flag_users where key = 'crack_it';
insert into flag_users values ('crack_it', '44444444-4444-4444-4444-444444444444');
select set_config('test.uid', '33333333-3333-3333-3333-333333333333', true);
do $$ begin assert crackit_status('ck-a') is null, 'flag off for non-tester'; end $$;
select set_config('test.uid', '44444444-4444-4444-4444-444444444444', true);
do $$ declare s jsonb := crackit_status('ck-a'); begin
  assert (s->>'unlocked')::boolean = false and s->>'answer' is null, 'locked: ' || s::text;
  assert crackit_start('ck-a', 28.54, -81.36)->>'reason' = 'not_checked_in';
end $$;
insert into checkins (user_id, venue_id, status) values ('44444444-4444-4444-4444-444444444444', 'ck-a', 'pending');
do $$ begin assert crackit_start('ck-a', 28.54, -81.36)->>'reason' = 'not_checked_in', 'pending must not unlock'; end $$;
update checkins set status = 'confirmed', confirmed_at = now() where venue_id = 'ck-a';
do $$ declare r jsonb; s jsonb; begin
  assert crackit_start('ck-a', 28.60, -81.36)->>'reason' = 'too_far';
  assert crackit_start('ck-a', 28.54, -81.36, true)->>'reason' = 'mock_location';
  assert crackit_hint()->>'reason' = 'not_playing';
  r := crackit_start('ck-a', 28.54, -81.36); assert (r->>'ok')::boolean, r::text;
  assert crackit_guess('qqqqq')->>'reason' = 'not_a_word';
  assert crackit_guess('abc')->>'reason' = 'five_letters';
  assert crackit_hint()->>'reason' = 'guess_first';
  r := crackit_guess('toast'); assert r->>'mark' = 'NNMNH' and r->>'answer' is null, r::text;
  r := crackit_hint(); assert (r->>'pos')::int in (1,2,3,4) and (r->>'ok')::boolean, r::text;
  assert crackit_hint()->>'pos' = r->>'pos', 'second hint returns the same';
  s := crackit_status('ck-a'); assert s->>'answer' is null and jsonb_array_length(s->'marks') = 1, 'resume: ' || s::text;
  -- second taproom same day does not unlock another puzzle
  assert (crackit_start('ck-b', 28.50, -81.30)->>'resumed')::boolean, 'second venue resumes, no new play';
  assert (select count(*) from crackit_plays) = 1;
  r := crackit_guess('STOUT'); assert (r->>'solved')::boolean and r->>'answer' = 'stout' and (r->>'streak')::int = 1, r::text;
  assert crackit_guess('lager')->>'reason' = 'finished';
  s := crackit_status('ck-a'); assert s->>'answer' = 'stout' and (s->>'finished')::boolean;
end $$;
-- streak: miss resets; gaps don't
insert into crackit_puzzles values (current_date - 10, 900, 'hoppy'), (current_date - 7, 901, 'lager'), (current_date - 3, 902, 'paper');
insert into crackit_plays (user_id, play_day, venue_id, solved, finished_at, guesses, marks) values
  ('44444444-4444-4444-4444-444444444444', current_date - 10, 'ck-a', false, now(), '{}', '{}'),
  ('44444444-4444-4444-4444-444444444444', current_date - 7, 'ck-a', true, now(), '{}', '{}'),
  ('44444444-4444-4444-4444-444444444444', current_date - 3, 'ck-a', true, now(), '{}', '{}');
do $$ begin assert crackit_streak('44444444-4444-4444-4444-444444444444') = 3, 'streak ' || crackit_streak('44444444-4444-4444-4444-444444444444'); end $$;
-- six misses finish the game
update crackit_plays set guesses = '{}', marks = '{}', solved = false, finished_at = null where play_day = crackit_day();
do $$ declare r jsonb; i int; begin
  for i in 1..6 loop r := crackit_guess('eerie'); end loop;
  assert (r->>'finished')::boolean and not (r->>'solved')::boolean and r->>'answer' = 'stout' and (r->>'streak')::int = 0, r::text;
end $$;
update app_config set value = 'plus' where key = 'crackit_hint';
do $$ begin assert (crackit_status('ck-a')->>'hint_available')::boolean = false, 'plus mode hides hint for non-member'; end $$;
select crackit_venue_month('ck-a', current_date);
\echo 'CRACK IT TESTS PASSED'
rollback;
