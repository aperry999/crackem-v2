-- Trivia: wrong answers fade one at a time (Aubrey, Dec 7). Instead of answering once and seeing
-- the right answer right away, the player can pick and change their pick for the full 15 seconds
-- while the three wrong answers drop out one by one, at 5, 10 and 15 s. At 15 s only the right
-- answer is left and the question is scored.
-- Scoring: 100 for a right final pick, plus up to 50 for speed, measured from when the player
-- settled on that final pick (half a second of grace, as before). Waiting for answers to drop
-- costs speed points; switching late to the right answer still scores 100+.
-- The server picks the drop order and only reveals drops as their time comes.

alter table trivia_answers add column if not exists drop_order int[];
alter table trivia_answers add column if not exists picked_at timestamptz;

-- Wrong answers gone so far for a served question.
create or replace function trivia_gone(a trivia_answers) returns int[]
language sql stable as $$
  select case when a.served_at is null or now() < a.served_at or a.drop_order is null then '{}'::int[]
              else coalesce(a.drop_order[1 : least(3, floor(extract(epoch from now() - a.served_at) / 5)::int)], '{}') end;
$$;

-- Score a question from the stored pick and close it (internal).
create or replace function trivia_settle(p_round bigint, p_n int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  a trivia_answers;
  r trivia_rounds;
  secs numeric;
  pts int := 0;
begin
  select * into a from trivia_answers where round_id = p_round and n = p_n for update;
  select * into r from trivia_rounds where id = p_round;
  if a.answered_at is not null then
    return jsonb_build_object('right_index', a.right_index, 'points', a.points, 'score', r.score, 'choice', a.choice,
      'fact', (select fact from trivia_questions where id = a.question_id), 'repeat', true);
  end if;
  if a.choice is not null and a.choice = a.right_index and a.picked_at is not null then
    secs := least(15, greatest(0, extract(epoch from a.picked_at - a.served_at) - 0.5));
    pts := 100 + round(50 * (15 - secs) / 15)::int;
  end if;
  update trivia_answers set answered_at = least(now(), served_at + interval '15 seconds'), points = pts
   where round_id = p_round and n = p_n;
  update trivia_rounds set score = score + pts, correct = correct + (pts > 0)::int,
         finished_at = case when p_n = 10 then now() else finished_at end
   where id = p_round returning * into r;
  return jsonb_build_object('right_index', a.right_index, 'points', pts, 'score', r.score, 'choice', a.choice,
    'fact', (select fact from trivia_questions where id = a.question_id));
end;
$$;
revoke all on function trivia_settle(bigint, int) from public, anon, authenticated;

create or replace function trivia_next(p_round bigint)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  a trivia_answers;
  q trivia_questions;
  stale record;
begin
  if not exists (select 1 from trivia_rounds where id = p_round and user_id = auth.uid()) then
    raise exception 'not your round';
  end if;
  -- An earlier question whose time ran out while away is scored on whatever was picked.
  for stale in select n from trivia_answers
                where round_id = p_round and served_at is not null and answered_at is null
                  and served_at < now() - interval '16 seconds' order by n loop
    perform trivia_settle(p_round, stale.n);
  end loop;
  select * into a from trivia_answers where round_id = p_round and answered_at is null order by n limit 1;
  if not found then return jsonb_build_object('done', true); end if;
  -- Read first: the question shows alone for 3 s; the answers and the 15 s clock start after.
  if a.served_at is null then
    update trivia_answers set served_at = now() + interval '3 seconds',
           drop_order = (select array_agg(i order by random()) from generate_series(0, 3) i where i <> right_index)
     where round_id = p_round and n = a.n returning * into a;
  elsif a.drop_order is null then
    update trivia_answers set drop_order = (select array_agg(i order by random()) from generate_series(0, 3) i where i <> right_index)
     where round_id = p_round and n = a.n returning * into a;
  end if;
  select * into q from trivia_questions where id = a.question_id;
  if now() < a.served_at then
    return jsonb_build_object('done', false, 'n', a.n, 'category', q.category, 'question', q.question,
      'options', null, 'read_ms', ceil(extract(epoch from a.served_at - now()) * 1000)::int, 'ms_left', 15000,
      'gone', '[]'::jsonb, 'pick', null);
  end if;
  return jsonb_build_object('done', false, 'n', a.n, 'category', q.category, 'question', q.question,
    'options', to_jsonb(a.options), 'read_ms', 0,
    'ms_left', least(15000, greatest(0, 15000 - (extract(epoch from now() - a.served_at) * 1000)::int)),
    'gone', to_jsonb(trivia_gone(a)), 'pick', a.choice);
end;
$$;

-- Pick (or change) an answer while the clock runs. Returns what has dropped so far.
create or replace function trivia_pick(p_round bigint, p_n int, p_choice int)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  a trivia_answers;
  g int[];
begin
  if not exists (select 1 from trivia_rounds where id = p_round and user_id = auth.uid()) then
    raise exception 'not your round';
  end if;
  select * into a from trivia_answers where round_id = p_round and n = p_n for update;
  if not found or a.served_at is null or now() < a.served_at then raise exception 'not served'; end if;
  g := trivia_gone(a);
  if a.answered_at is not null or now() > a.served_at + interval '15.5 seconds' then
    return jsonb_build_object('ok', false, 'reason', 'closed', 'gone', to_jsonb(g));
  end if;
  if p_choice is null or p_choice not between 0 and 3 or p_choice = any(g) then
    return jsonb_build_object('ok', false, 'reason', 'gone', 'gone', to_jsonb(g), 'pick', a.choice);
  end if;
  if a.choice is distinct from p_choice then
    update trivia_answers set choice = p_choice, picked_at = now() where round_id = p_round and n = p_n;
  end if;
  return jsonb_build_object('ok', true, 'pick', p_choice, 'gone', to_jsonb(g));
end;
$$;
grant execute on function trivia_pick(bigint, int, int) to authenticated;

-- At 15 s: score the question on the final pick and show the answer.
create or replace function trivia_finish(p_round bigint, p_n int)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare a trivia_answers;
begin
  if not exists (select 1 from trivia_rounds where id = p_round and user_id = auth.uid()) then
    raise exception 'not your round';
  end if;
  select * into a from trivia_answers where round_id = p_round and n = p_n;
  if not found or a.served_at is null then raise exception 'not served'; end if;
  if a.answered_at is null and now() < a.served_at + interval '14.6 seconds' then
    return jsonb_build_object('wait_ms', ceil(extract(epoch from a.served_at + interval '15 seconds' - now()) * 1000)::int);
  end if;
  return trivia_settle(p_round, p_n);
end;
$$;
grant execute on function trivia_finish(bigint, int) to authenticated;

-- The old one-tap answer (app builds before this change): record the tap as the pick and score it
-- right away, as those builds expect. It can't see drops, so it gains nothing over trivia_pick.
create or replace function trivia_answer(p_round bigint, p_n int, p_choice int)
returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from trivia_rounds where id = p_round and user_id = auth.uid()) then
    raise exception 'not your round';
  end if;
  if p_choice is not null then perform trivia_pick(p_round, p_n, p_choice); end if;
  return trivia_settle(p_round, p_n);
end;
$$;
