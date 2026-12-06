-- Run after supabase/tests/trivia.sql: user 2222 has played one full round at sp1 from a 12-question pool.
\set ON_ERROR_STOP 1
select set_config('test.uid','22222222-2222-2222-2222-222222222222', false);
\echo fun fact loads and comes back on the answer
select trivia_load_questions((select jsonb_agg(jsonb_build_object('week_of', trivia_week('sp1'), 'category','Beer',
  'question','Q'||g, 'correct','right'||g, 'wrong', jsonb_build_array('w1','w2','w3'), 'fact', 'Fact '||g))
  from generate_series(1,12) g))->>'loaded' as reloaded;
\echo no repeats: a second round (yesterday's lock moved) gets the 2 unseen questions first
update trivia_rounds set play_day = play_day - 1 where user_id = '22222222-2222-2222-2222-222222222222';
select (trivia_start('sp1', 28.60, -81.36)->>'ok') as ok2;
with mine as (select id, play_day from trivia_rounds where user_id = '22222222-2222-2222-2222-222222222222'),
     seen as (select a.question_id from trivia_answers a join mine m on m.id = a.round_id where m.play_day < trivia_day('sp1')),
     cur as (select a.question_id from trivia_answers a join mine m on m.id = a.round_id where m.play_day = trivia_day('sp1'))
select count(*) filter (where question_id not in (select question_id from seen)) as unseen_served_expect_2 from cur;
\echo halftime after 5 right answers, fact on each answer
do $$ declare rid bigint; q jsonb; k int; res jsonb; begin
  select id into rid from trivia_rounds where play_day = trivia_day('sp1') and user_id = '22222222-2222-2222-2222-222222222222';
  for k in 1..5 loop
    q := trivia_next(rid);
    update trivia_answers set served_at = served_at - interval '3 seconds' where round_id = rid and n = (q->>'n')::int;
    q := trivia_next(rid);
    res := trivia_answer(rid, k, (select right_index from trivia_answers where round_id = rid and n = k));
    if res->>'fact' not like 'Fact %' then raise exception 'no fact: %', res; end if;
  end loop;
  raise notice 'halftime %', trivia_halftime(rid);
end $$;
\echo answering during the read is refused
do $$ declare rid bigint; q jsonb; begin
  select id into rid from trivia_rounds where play_day = trivia_day('sp1') and user_id = '22222222-2222-2222-2222-222222222222';
  q := trivia_next(rid);
  begin perform trivia_answer(rid, 6, 0); raise exception 'should have refused';
  exception when others then if sqlerrm <> 'not served' then raise; end if; end;
  raise notice 'refused during read: ok';
end $$;
\echo staff activity
select trivia_activity(14)->'totals' as totals, jsonb_array_length(trivia_activity(14)->'days') as days;
select set_config('test.uid','44444444-4444-4444-4444-444444444444', false);
\set ON_ERROR_STOP 0
select trivia_activity(14);
\set ON_ERROR_STOP 1
\echo round 2: waits for the delay, then opens once; a third is refused
select set_config('test.uid','22222222-2222-2222-2222-222222222222', false);
delete from app_config where key = 'trivia_round2_minutes';
update trivia_rounds set finished_at = now() where user_id = '22222222-2222-2222-2222-222222222222' and play_day = trivia_day('sp1');
select trivia_start('sp1', 28.60, -81.36) - 'ready_at' as wait,
       (trivia_status('sp1')->>'rounds_today') as today, (trivia_status('sp1')->>'round2_minutes') as mins,
       (trivia_status('sp1')->>'round2_at')::timestamptz - now() as opens_in;
select admin_set_trivia_round2(0);
select trivia_start('sp1', 28.60, -81.36) - 'round' as second;
select trivia_start('sp1', 28.60, -81.36)->>'reason' as third, trivia_status('sp1')->>'played_today' as played_today;
select admin_set_trivia_round2(15);
