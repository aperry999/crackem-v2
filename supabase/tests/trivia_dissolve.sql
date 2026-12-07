-- Run after trivia_pacing.sql (user 2222, venue sp1).
\set ON_ERROR_STOP 1
select set_config('test.uid','22222222-2222-2222-2222-222222222222', false);
update trivia_rounds set play_day = play_day - 3 where user_id = '22222222-2222-2222-2222-222222222222';
select admin_set_trivia_round2(0);
insert into checkins (user_id, venue_id, location, status, dwell_from) values ('22222222-2222-2222-2222-222222222222','sp1', st_setsrid(st_makepoint(-81.36,28.60),4326)::geography, 'pending', now());
select trivia_load_questions((select jsonb_agg(jsonb_build_object('week_of', trivia_week('sp1'), 'category','Beer',
  'question','D'||g, 'correct','right'||g, 'wrong', jsonb_build_array('w1','w2','w3'), 'fact', 'Fact '||g))
  from generate_series(1,12) g))->>'loaded' as loaded;
select (trivia_start('sp1', 28.60, -81.36)->>'ok') as started;
do $$ declare rid bigint; q jsonb; a trivia_answers; w int; r jsonb; p jsonb; begin
  select id into rid from trivia_rounds where play_day = trivia_day('sp1') and user_id = '22222222-2222-2222-2222-222222222222' order by id desc limit 1;
  -- Q1: during the read nothing is gone; open it.
  q := trivia_next(rid);
  if q->'gone' <> '[]'::jsonb then raise exception 'gone during read'; end if;
  update trivia_answers set served_at = now() - interval '1 second' where round_id = rid and n = 1 returning * into a;
  if cardinality(a.drop_order) <> 3 or a.right_index = any(a.drop_order) then raise exception 'bad drop order %', a; end if;
  select drop_order[1] into w from trivia_answers where round_id = rid and n = 1;
  -- pick a wrong one at 1 s, nothing dropped yet
  p := trivia_pick(rid, 1, w);
  if not (p->>'ok')::boolean or p->'gone' <> '[]'::jsonb then raise exception 'pick1 %', p; end if;
  -- finishing early waits
  r := trivia_finish(rid, 1);
  if r->>'wait_ms' is null then raise exception 'finish should wait %', r; end if;
  -- at 6 s the first wrong answer is gone; picking it again is refused
  update trivia_answers set served_at = now() - interval '6 seconds' where round_id = rid and n = 1;
  p := trivia_pick(rid, 1, w);
  if (p->>'ok')::boolean or p->>'reason' <> 'gone' or jsonb_array_length(p->'gone') <> 1 then raise exception 'pick gone %', p; end if;
  q := trivia_next(rid);
  if (q->>'n')::int <> 1 or jsonb_array_length(q->'gone') <> 1 or (q->>'pick')::int <> w then raise exception 'next mid %', q; end if;
  -- switch to the right answer at 6 s (picked_at now; served 6 s ago -> 5.5 s used)
  p := trivia_pick(rid, 1, a.right_index);
  if not (p->>'ok')::boolean then raise exception 'pick right %', p; end if;
  -- 15 s: score it
  update trivia_answers set served_at = now() - interval '15 seconds', picked_at = now() - interval '9 seconds' where round_id = rid and n = 1;
  q := trivia_next(rid);  -- not stale yet (16 s), still q1 with all 3 gone
  if jsonb_array_length(q->'gone') <> 3 then raise exception 'all gone at 15 %', q; end if;
  r := trivia_finish(rid, 1);
  raise notice 'q1 finish % (expect 132 = 100 + round(50*(15-5.5)/15))', r->>'points';
  if (r->>'points')::int <> 132 then raise exception 'points %', r; end if;
  -- picks after the end are refused
  p := trivia_pick(rid, 1, a.right_index);
  if (p->>'ok')::boolean then raise exception 'late pick ok'; end if;
  -- Q2: walk away with a wrong pick; next call settles it at 0 and serves Q3
  q := trivia_next(rid);
  update trivia_answers set served_at = now() - interval '2 seconds' where round_id = rid and n = 2 returning * into a;
  perform trivia_pick(rid, 2, a.drop_order[3]);
  update trivia_answers set served_at = now() - interval '20 seconds' where round_id = rid and n = 2;
  q := trivia_next(rid);
  if (q->>'n')::int <> 3 then raise exception 'stale not settled %', q; end if;
  if (select points from trivia_answers where round_id = rid and n = 2) <> 0 then raise exception 'stale points'; end if;
  -- Q3: old one-tap answer path still works and scores immediately
  update trivia_answers set served_at = now() - interval '2 seconds' where round_id = rid and n = 3 returning * into a;
  r := trivia_answer(rid, 3, a.right_index);
  raise notice 'old answer points % (expect ~145)', r->>'points';
  if (r->>'points')::int < 140 then raise exception 'old path %', r; end if;
  raise notice 'score %', (select score from trivia_rounds where id = rid);
end $$;
select admin_set_trivia_round2(15);
