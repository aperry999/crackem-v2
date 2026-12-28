-- Liebation: four rounds with one break, score screens, people-you've-fooled count, and the
-- "lie of the half" break vote (Aubrey's brief, Dec 28). Internal names keep the dc_ prefix.
--
-- A night now runs: round 1, 30 s scores, round 2, break, (lie of the half winner, 10 s),
-- round 3, 30 s scores, round 4 (the player round), final. Rounds per night (dc_rounds), the
-- round the break follows (dc_break_after_round) and the scores length (dc_scores_secs) are
-- settings. The player round is always the last round. Rematches keep dc_rematch_rounds (3) and
-- have no break: score screens between all their rounds.

insert into app_config (key, value) values
  ('dc_rounds', '4'), ('dc_mult_r4', '4'), ('dc_break_after_round', '2'), ('dc_scores_secs', '30'), ('dc_half_lie_secs', '10')
on conflict (key) do nothing;

alter table dc_nights drop constraint if exists dc_nights_phase_check;
alter table dc_nights add constraint dc_nights_phase_check
  check (phase in ('lobby', 'write', 'vote', 'reveal', 'scores', 'break', 'halflie', 'final'));

-- Lie of the half: the ranked player lies from the rounds before the break (picked when it
-- starts), and one vote per player for the funniest.
alter table dc_nights add column if not exists half_lies uuid[];
create table if not exists dc_half_votes (
  night_id  bigint not null references dc_nights(id) on delete cascade,
  user_id   uuid not null references auth.users(id) on delete cascade,
  fake_id   uuid not null references dc_fakes(id) on delete cascade,
  voted_at  timestamptz not null default now(),
  primary key (night_id, user_id)
);
alter table dc_half_votes enable row level security;

-- A new night (not a rematch) takes its round count from the dc_rounds setting.
create or replace function dc_nights_inherit_break() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.break_secs is null and new.parent_night_id is not null then
    select break_secs into new.break_secs from dc_nights where id = new.parent_night_id;
  end if;
  if new.parent_night_id is null then
    new.rounds := greatest(1, coalesce(dc_cfg('dc_rounds', new.venue_id)::int, 4));
  end if;
  return new;
end $$;

-- Nights already scheduled (nobody playing yet) get the new round count too.
update dc_nights set rounds = greatest(1, coalesce(dc_cfg('dc_rounds', venue_id)::int, 4))
 where parent_night_id is null and status in ('scheduled', 'lobby') and started_at is null;

create or replace function dc_snapshot(p_venue text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_object_agg(k, dc_cfg(k, p_venue))
    from unnest(array['dc_write_secs','dc_vote_secs','dc_reveal_secs','dc_break_secs','dc_grace_secs',
      'dc_submit_grace_secs','dc_mult_r1','dc_mult_r2','dc_mult_r3','dc_mult_r4','dc_pts_truth','dc_pts_fooled',
      'dc_show_all_max','dc_vote_set_size','dc_min_options','dc_min_players','dc_cancel_after_mins',
      'dc_lobby_open_mins','dc_r3_min_optins','dc_rate_cents','dc_free_under','dc_cap_cents',
      'dc_rematch_on','dc_rematch_window_secs','dc_rematch_decide_secs','dc_rematch_min_yes','dc_rematch_rounds',
      'dc_rematch_max','dc_after_dark_rematch',
      'dc_promo_every_secs','dc_promo_show_secs','dc_promo_max_images',
      'dc_rounds','dc_break_after_round','dc_scores_secs','dc_half_lie_secs']) k;
$$;

-- How long a night runs if every timer runs out: questions, the break (main nights only), the
-- lie-of-the-half screen, and a scores screen between every other pair of rounds.
create or replace function dc_night_secs(p_night dc_nights, p_rounds int, p_rematch boolean) returns numeric
language sql stable security definer set search_path = public as $$
  select p_rounds * 5 * (dc_set(p_night, 'dc_write_secs') + dc_set(p_night, 'dc_vote_secs') + dc_set(p_night, 'dc_reveal_secs'))
         + case when not p_rematch and p_rounds > dc_set(p_night, 'dc_break_after_round')
                then dc_set(p_night, 'dc_break_secs') + dc_set(p_night, 'dc_half_lie_secs') else 0 end
         + greatest(p_rounds - 1 - case when not p_rematch and p_rounds > dc_set(p_night, 'dc_break_after_round') then 1 else 0 end, 0)
           * dc_set(p_night, 'dc_scores_secs');
$$;
create or replace function dc_night_secs(p_night dc_nights, p_rounds int) returns numeric
language sql stable security definer set search_path = public as $$
  select dc_night_secs(p_night, p_rounds, p_night.parent_night_id is not null);
$$;

-- The calendar event lasts as long as the night can run (it used to be a flat hour).
create or replace function dc_nights_event_length() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.event_id is not null and new.status in ('scheduled', 'lobby') then
    update events set ends_at = new.starts_at
           + ceil(dc_night_secs(new, new.rounds, new.parent_night_id is not null) / 300) * interval '5 minutes'
     where id = new.event_id;
  end if;
  return null;
end $$;
drop trigger if exists dc_nights_event_length on dc_nights;
create trigger dc_nights_event_length after update of event_id, break_secs, rounds, starts_at on dc_nights
  for each row execute function dc_nights_event_length();
update events e set ends_at = n.starts_at + ceil(dc_night_secs(n, n.rounds, n.parent_night_id is not null) / 300) * interval '5 minutes'
  from dc_nights n where e.id = n.event_id and n.status in ('scheduled', 'lobby');

-- People you've fooled, all time: finished nights, rematches included, test breweries not (the
-- same nights as the Straight Face badge).
create or replace function dc_fooled_all(p_uid uuid) returns int
language sql stable security definer set search_path = public as $$
  select coalesce(sum(p.fooled_total), 0)::int
    from dc_players p join dc_nights n on n.id = p.night_id join venues v on v.id = n.venue_id
   where p.user_id = p_uid and n.status = 'finished' and v.test_owner is null;
$$;
-- Milestones: 10, 25, 50, 100, then every 100.
create or replace function dc_fool_next(p int) returns int
language sql immutable as $$
  select case when p < 10 then 10 when p < 25 then 25 when p < 50 then 50 else (p / 100 + 1) * 100 end;
$$;
create or replace function dc_fool_passed(p_before int, p_after int) returns int
language sql immutable as $$
  select max(m) from (select unnest(array[10, 25, 50]) m union all select generate_series(100, greatest(p_after, 0), 100)) x
   where m > p_before and m <= p_after;
$$;
-- You tab: the Liebation section's headline.
create or replace function dc_my_liebation() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when auth.uid() is not null then jsonb_build_object(
    'played', (select count(*) from dc_players p join dc_nights n on n.id = p.night_id
                where p.user_id = auth.uid() and n.status = 'finished'),
    'fooled', f.n, 'next', dc_fool_next(f.n), 'to_next', dc_fool_next(f.n) - f.n) end
    from (select dc_fooled_all(auth.uid()) n) f;
$$;
revoke execute on function dc_my_liebation() from public, anon;
grant execute on function dc_my_liebation() to authenticated;

-- Lie of the half --------------------------------------------------------------------------
-- Everyone who wrote a lie (merged lies have more than one author).
create or replace function dc_fake_authors(p_fake uuid) returns uuid[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(user_id order by created_at), '{}') from dc_fakes
   where (id = p_fake or merged_into = p_fake) and user_id is not null;
$$;
-- Ranks the player lies from the rounds so far by players fooled (random tie-break). Fewer than
-- 2 lies: no vote tonight.
create or replace function dc_half_pick(p_night bigint) returns void
language sql volatile security definer set search_path = public as $$
  update dc_nights n set half_lies = coalesce((
    select case when count(*) >= 2 then array_agg(c.id order by c.fooled desc, c.rnd) end
      from (select f.id, (select count(*) from dc_votes vt where vt.fake_id = f.id) fooled, random() rnd
              from dc_fakes f join dc_night_questions q on q.id = f.nq_id
             where q.night_id = p_night and q.round_no <= n.round_no and f.kind = 'player' and f.user_id is not null
               and not f.hidden and f.merged_into is null) c), '{}')
   where n.id = p_night;
$$;
-- What one player sees: up to 8 of the ranked lies, not their own, and their vote.
create or replace function dc_half_options(n dc_nights, p_uid uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  with o as (
    select f.id, f.display_text, q.question_text, x.ord
      from unnest(coalesce(n.half_lies, '{}')) with ordinality x(id, ord)
      join dc_fakes f on f.id = x.id join dc_night_questions q on q.id = f.nq_id
     where not f.hidden and f.merged_into is null and not (p_uid = any(dc_fake_authors(f.id)))
     order by x.ord limit 8)
  select case when (select count(*) from o) >= 2 then jsonb_build_object(
    'options', (select jsonb_agg(jsonb_build_object('id', id, 'text', display_text, 'question', question_text) order by ord) from o),
    'my_vote', (select fake_id from dc_half_votes where night_id = n.id and user_id = p_uid)) end;
$$;
-- The winning lie or lies (ties show together), with authors' names and selfie keys.
create or replace function dc_half_winners(n dc_nights) returns jsonb
language sql stable security definer set search_path = public as $$
  with v as (select h.fake_id, count(*) c from dc_half_votes h join dc_fakes f on f.id = h.fake_id
              where h.night_id = n.id and not f.hidden group by 1),
       m as (select max(c) mx from v)
  select coalesce(jsonb_agg(jsonb_build_object('text', f.display_text, 'question', q.question_text, 'votes', v.c,
           'authors', (select coalesce(jsonb_agg(jsonb_build_object('name', dc_label(n.id, a), 'photo', dc_photo(n.id, a))), '[]')
                         from unnest(dc_fake_authors(f.id)) a)) order by f.created_at), '[]')
    from v join m on v.c = m.mx join dc_fakes f on f.id = v.fake_id join dc_night_questions q on q.id = f.nq_id;
$$;
create or replace function dc_half_vote(p_night bigint, p_fake uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  opts jsonb;
begin
  select * into n from dc_nights where id = p_night;
  if not found or n.status <> 'live' or n.phase <> 'break' then return jsonb_build_object('ok', false, 'reason', 'closed'); end if;
  if not exists (select 1 from dc_players where night_id = p_night and user_id = auth.uid() and left_at is null) then
    return jsonb_build_object('ok', false, 'reason', 'not_joined');
  end if;
  opts := dc_half_options(n, auth.uid());
  if opts is null or not exists (select 1 from jsonb_array_elements(opts->'options') o where o->>'id' = p_fake::text) then
    return jsonb_build_object('ok', false, 'reason', 'not_an_option');
  end if;
  insert into dc_half_votes (night_id, user_id, fake_id) values (p_night, auth.uid(), p_fake)
  on conflict (night_id, user_id) do update set fake_id = excluded.fake_id, voted_at = now();
  return jsonb_build_object('ok', true);
end $$;
revoke execute on function dc_half_vote(bigint, uuid) from public, anon;
grant execute on function dc_half_vote(bigint, uuid) to authenticated;
revoke execute on function dc_half_pick(bigint), dc_half_options(dc_nights, uuid), dc_half_winners(dc_nights),
  dc_fake_authors(uuid), dc_fooled_all(uuid) from public, anon, authenticated;

-- Engine, phone state and TV state ------------------------------------------------------------
create or replace function dc_advance(p_night bigint) returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  cnt int;
begin
  select * into n from dc_nights where id = p_night for update;
  if not found then return 'missing'; end if;
  -- After the final screen: the rematch vote's decision point.
  if n.status = 'finished' and n.rematch_state = 'voting' then
    if n.phase_ends_at is null or dc_now() < n.phase_ends_at then return 'not_yet'; end if;
    return dc_rematch_decide(p_night);
  end if;
  if n.status in ('finished', 'cancelled', 'paused') then return n.status; end if;
  if n.phase_ends_at is null or dc_now() < n.phase_ends_at then return 'not_yet'; end if;

  if n.status = 'scheduled' then
    update dc_nights set status = 'lobby', phase = 'lobby', phase_ends_at = starts_at where id = p_night;
    return 'lobby';
  end if;

  if n.status = 'lobby' then
    select count(*) into cnt from dc_players where night_id = p_night;
    if cnt >= dc_set(n, 'dc_min_players') then
      update dc_nights set status = 'live', started_at = dc_now(), settings = dc_snapshot(venue_id) where id = p_night;
      perform dc_open_question(p_night, 1, 1);
      return 'started';
    elsif dc_now() >= n.starts_at + ((dc_set(n, 'dc_cancel_after_mins')) * interval '1 minute') then
      update dc_nights set status = 'cancelled', phase_ends_at = null,
             problem = 'Cancelled: fewer than ' || dc_set(n, 'dc_min_players') || ' players joined.' where id = p_night;
      update events set gone_at = now() where id = n.event_id;
      return 'cancelled';
    else
      -- Wait for players; check again shortly (and the moment someone joins).
      update dc_nights set phase_ends_at = least(dc_now() + interval '30 seconds',
             n.starts_at + ((dc_set(n, 'dc_cancel_after_mins')) * interval '1 minute')) where id = p_night;
      return 'waiting';
    end if;
  end if;

  -- live
  if n.phase = 'write' then
    perform dc_build_votes(n.current_nq_id);
    return 'vote';
  elsif n.phase = 'vote' then
    perform dc_score(n.current_nq_id);
    update dc_nights set phase = 'reveal', phase_ends_at = dc_now() + ((dc_set(n, 'dc_reveal_secs')) * interval '1 second')
     where id = p_night;
    return 'reveal';
  elsif n.phase = 'reveal' then
    if n.q_no < 5 then
      perform dc_open_question(p_night, n.round_no, n.q_no + 1);
      return 'write';
    elsif n.round_no < n.rounds then
      -- One break, after round dc_break_after_round (2), on main nights only; a short scores
      -- screen after every other round (rematches: after every round).
      if n.parent_night_id is null and n.round_no = dc_set(n, 'dc_break_after_round')::int then
        perform dc_half_pick(p_night);
        update dc_nights set phase = 'break', phase_ends_at = dc_now() + ((dc_set(n, 'dc_break_secs')) * interval '1 second')
         where id = p_night;
        return 'break';
      elsif dc_set(n, 'dc_scores_secs') > 0 then
        update dc_nights set phase = 'scores', phase_ends_at = dc_now() + ((dc_set(n, 'dc_scores_secs')) * interval '1 second')
         where id = p_night;
        return 'scores';
      end if;
      if n.round_no + 1 = n.rounds then perform dc_pick_featured(p_night); end if;
      perform dc_open_question(p_night, n.round_no + 1, 1);
      return 'write';
    else
      perform dc_finish(p_night);
      return 'final';
    end if;
  elsif n.phase in ('break', 'scores', 'halflie') then
    -- Lie of the half: the winner shows on the TV for a few seconds before the next round.
    if n.phase = 'break' and dc_set(n, 'dc_half_lie_secs') > 0
       and exists (select 1 from dc_half_votes h join dc_fakes f on f.id = h.fake_id where h.night_id = p_night and not f.hidden) then
      update dc_nights set phase = 'halflie', phase_ends_at = dc_now() + ((dc_set(n, 'dc_half_lie_secs')) * interval '1 second')
       where id = p_night;
      return 'halflie';
    end if;
    -- The player round is always the last round.
    if n.round_no + 1 = n.rounds then perform dc_pick_featured(p_night); end if;
    perform dc_open_question(p_night, n.round_no + 1, 1);
    return 'write';
  end if;
  return 'noop';
end $$;

create or replace function dc_open_question(p_night bigint, p_round int, p_q int) returns boolean
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  q dc_questions;
  pl dc_players;
  pr dc_prompts;
  nqid bigint;
  kinds text[];
  k text;
begin
  select * into n from dc_nights where id = p_night;
  if p_round = n.rounds then
    select * into pl from dc_players where night_id = p_night and featured_order = p_q;
  end if;
  if pl.user_id is not null then
    select * into pr from dc_prompts where id = pl.prompt_id;
    insert into dc_night_questions (night_id, round_no, q_no, subject_user_id, question_text, truth_text, house_lies, multiplier, opened_at)
    values (p_night, p_round, p_q, pl.user_id, replace(pr.prompt, '{name}', dc_first_name(pl.user_id)),
            pl.prompt_answer, pr.house_lies, coalesce(dc_set(n, 'dc_mult_r' || p_round), p_round)::int, dc_now())
    returning id into nqid;
  else
    kinds := case when p_round = 2 and p_q <= 2 then array['brewery', 'general']
                  when p_round = 2 then array['local', 'general']
                  else array['general'] end;
    foreach k in array kinds loop
      q := dc_pick_question(n, k);
      exit when q.id is not null;
    end loop;
    if q.id is null then
      update dc_nights set status = 'paused', paused_remaining_ms = 0,
             problem = format('Out of questions for round %s question %s. Approve more questions, then resume.', p_round, p_q)
       where id = p_night;
      return false;
    end if;
    insert into dc_night_questions (night_id, round_no, q_no, question_id, question_text, truth_text, house_lies, multiplier, opened_at)
    values (p_night, p_round, p_q, q.id, q.question, q.answer, q.house_lies,
            coalesce(dc_set(n, 'dc_mult_r' || p_round), p_round)::int, dc_now())
    returning id into nqid;
    insert into dc_seen (user_id, question_id)
    select user_id, q.id from dc_players where night_id = p_night on conflict do nothing;
  end if;
  update dc_nights set round_no = p_round, q_no = p_q, phase = 'write', current_nq_id = nqid, problem = null,
         phase_ends_at = dc_now() + ((dc_set(n, 'dc_write_secs')) * interval '1 second')
   where id = p_night;
  return true;
end $$;

create or replace function dc_set_prompt(p_night bigint, p_prompt bigint, p_answer text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  a text := trim(regexp_replace(coalesce(p_answer, ''), '\s+', ' ', 'g'));
begin
  select * into n from dc_nights where id = p_night;
  if not exists (select 1 from dc_players where night_id = p_night and user_id = auth.uid()) then
    return jsonb_build_object('ok', false, 'reason', 'not_joined');
  end if;
  if coalesce(n.round_no, 0) >= n.rounds or n.status in ('finished', 'cancelled') then return jsonb_build_object('ok', false, 'reason', 'too_late'); end if;
  if p_prompt is null then
    update dc_players set prompt_id = null, prompt_answer = null where night_id = p_night and user_id = auth.uid();
    return jsonb_build_object('ok', true);
  end if;
  if not exists (select 1 from dc_prompts where id = p_prompt and active) then return jsonb_build_object('ok', false, 'reason', 'bad_prompt'); end if;
  -- A rematch asks for a new prompt: not one this player already answered tonight.
  if exists (select 1 from dc_players p join dc_nights o on o.id = p.night_id
              where p.user_id = auth.uid() and p.prompt_id = p_prompt and o.id <> p_night
                and coalesce(o.root_night_id, o.id) = coalesce(n.root_night_id, n.id)) then
    return jsonb_build_object('ok', false, 'reason', 'answered_tonight');
  end if;
  if length(a) < 1 then return jsonb_build_object('ok', false, 'reason', 'empty'); end if;
  if length(a) > 60 then return jsonb_build_object('ok', false, 'reason', 'too_long'); end if;
  if dc_blocked(a, n.mode) then return jsonb_build_object('ok', false, 'reason', 'blocked'); end if;
  update dc_players set prompt_id = p_prompt, prompt_answer = a where night_id = p_night and user_id = auth.uid();
  return jsonb_build_object('ok', true);
end $$;

create or replace function dc_rematch_decide(p_night bigint) returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  v venues;
  yes_n int;
  start_at timestamptz;
  ends_at timestamptz;
  st record;
  rid bigint;
  code text;
  want_ad boolean;
  why text;
begin
  select * into n from dc_nights where id = p_night;
  select * into v from venues where id = n.venue_id;
  select count(*) into yes_n from dc_rematch_votes r join dc_players p on p.night_id = r.night_id and p.user_id = r.user_id
   where r.night_id = p_night and r.yes and p.left_at is null;
  start_at := n.rematch_ends_at;
  ends_at := start_at + dc_night_secs(n, dc_set(n, 'dc_rematch_rounds')::int, true) * interval '1 second';
  if yes_n < dc_set(n, 'dc_rematch_min_yes') then why := 'not_enough';
  elsif (select count(*) from dc_nights r where r.root_night_id = coalesce(n.root_night_id, n.id)) >= dc_set(n, 'dc_rematch_max') then why := 'max';
  elsif v.hours is not null and v.hours <> '{}'::jsonb then
    select * into st from venue_open_status(v.hours, venue_tz(v.id), start_at);
    if not coalesce(st.open_now, false) or st.closes_at is null or ends_at > st.closes_at then why := 'closing'; end if;
  end if;
  if why is not null then
    update dc_nights set rematch_state = 'declined', rematch_reason = why, phase_ends_at = null where id = p_night;
    perform dc_notify(p_night, 'rematch', jsonb_build_object('state', 'declined'));
    return 'rematch_declined';
  end if;

  -- Same room code, so the TV page moves on to the rematch by itself (unless a new night took it).
  code := case when exists (select 1 from dc_nights where room_code = n.room_code and status not in ('finished', 'cancelled'))
               then dc_new_room_code() else n.room_code end;
  want_ad := dc_set(n, 'dc_after_dark_rematch') = 1 and n.mode = 'family'
             and not exists (select 1 from dc_rematch_votes r join dc_players p on p.night_id = r.night_id and p.user_id = r.user_id
                              where r.night_id = p_night and r.yes and p.left_at is null and r.after_dark is not true);
  insert into dc_nights (venue_id, market_id, starts_at, local_date, mode, room_code, no_charge, status, phase, phase_ends_at,
                         created_by, rounds, parent_night_id, root_night_id, rematch_allowed, ad_requested)
  values (n.venue_id, n.market_id, start_at, n.local_date, n.mode, code, true, 'lobby', 'lobby', start_at,
          n.created_by, dc_set(n, 'dc_rematch_rounds')::int, n.id, coalesce(n.root_night_id, n.id), n.rematch_allowed, want_ad)
  returning id into rid;
  insert into dc_players (night_id, user_id, joined_at, join_method, checkin_id, is_admin)
  select rid, p.user_id, dc_now(), 'rematch', p.checkin_id, p.is_admin
    from dc_rematch_votes r join dc_players p on p.night_id = r.night_id and p.user_id = r.user_id
   where r.night_id = p_night and r.yes and p.left_at is null
   order by r.voted_at;
  update dc_nights set rematch_state = 'created', rematch_night_id = rid, phase_ends_at = null where id = p_night;
  -- Photos: copied by the Edge Function through the Storage API (runs after this commits).
  if exists (select 1 from dc_players where night_id = p_night and photo_path is not null and not photo_hidden) then
    begin
      perform net.http_post(url := 'https://dxdeqsoixtrbxyyhefdg.supabase.co/functions/v1/dc-photo-copy',
                            headers := '{"Content-Type": "application/json"}'::jsonb,
                            body := jsonb_build_object('night', rid), timeout_milliseconds := 30000);
    exception when others then null;
    end;
  end if;
  if want_ad then
    perform email_aubrey('Approve an After dark Liebation rematch at ' || v.name,
      'Every player who voted for the rematch at ' || v.name || ' (night ' || rid || ') asked for After dark. '
      || 'It starts at ' || to_char(start_at at time zone venue_tz(v.id), 'HH12:MI AM') || ' local time and stays Family unless '
      || 'you approve it before then: Crackem app > You > Liebation staff > the rematch > Approve After dark.');
  end if;
  perform dc_notify(p_night, 'rematch', jsonb_build_object('state', 'created', 'night_id', rid));
  return 'rematch_created';
end $$;

create or replace function dc_state(p_night bigint) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  n dc_nights;
  me dc_players;
  nq dc_night_questions;
  v venues;
  active boolean;
  res jsonb;
  fa int;
begin
  perform dc_touch(p_night);
  select * into n from dc_nights where id = p_night;
  if not found or not dc_visible(n) then return null; end if;
  select * into v from venues where id = n.venue_id;
  select * into me from dc_players where night_id = p_night and user_id = uid;
  select * into nq from dc_night_questions where id = n.current_nq_id;
  active := me.user_id is not null and nq.id is not null and me.joined_at <= nq.opened_at
            and uid is distinct from nq.subject_user_id;

  res := jsonb_build_object(
    'night_id', n.id, 'venue_id', n.venue_id, 'venue', v.name, 'starts_at', n.starts_at, 'mode', n.mode,
    'status', n.status, 'phase', n.phase, 'round', n.round_no, 'q', n.q_no,
    'rounds', n.rounds, 'break_secs', dc_set(n, 'dc_break_secs'),
    'ends_at', n.phase_ends_at, 'paused_remaining_ms', n.paused_remaining_ms, 'server_now', dc_now(),
    'room_code', case when (me.user_id is not null and me.left_at is null) or dc_can_manage(n.venue_id) then n.room_code end,
    'players', (select count(*) from dc_players where night_id = p_night and left_at is null),
    'joined', me.user_id is not null and me.left_at is null,
    'left', me.left_at is not null,
    'staff', dc_can_manage(n.venue_id),
    -- Only the first 3 players still in the night call dc_advance at zero (Aubrey, Dec 21); the TV
    -- and the 5-second backstop job cover the rest.
    'advancer', me.user_id is not null and me.left_at is null
                and (select count(*) from dc_players p where p.night_id = p_night and p.left_at is null
                       and (p.joined_at, p.user_id) < (me.joined_at, me.user_id)) < 3,
    'promos', dc_promo_info(n),
    'tv_url', 'https://crackem-support.pages.dev/dc/?code=' || n.room_code,
    -- Their check-in here, so the game screen can confirm it once the dwell time is up.
    'checkin', (select jsonb_build_object('id', c.id, 'status', c.status,
                  'ready_at', c.dwell_from + dwell_minutes() * interval '1 minute')
                  from checkins c where me.user_id is not null and c.user_id = uid and c.venue_id = n.venue_id
                   and ((c.status = 'pending' and c.created_at > now() - interval '3 hours')
                        or (c.status = 'confirmed' and c.confirmed_at > n.starts_at - interval '6 hours'))
                 order by (c.status = 'confirmed') desc, c.created_at desc limit 1),
    'me', case when me.user_id is not null and me.left_at is null then jsonb_build_object(
            'score', me.score, 'place', me.place, 'eligible', me.eligible, 'name', dc_label(p_night, uid),
            'prompt_id', me.prompt_id, 'prompt_answer', me.prompt_answer, 'active', active,
            'photo', dc_photo(p_night, uid), 'photo_set', me.photo_path is not null,
            'subject', nq.subject_user_id is not null and uid = nq.subject_user_id) end);

  if n.phase in ('write', 'vote', 'reveal') and nq.id is not null then
    res := res || jsonb_build_object('question', jsonb_build_object(
      'id', nq.id, 'text', nq.question_text, 'multiplier', nq.multiplier,
      'about', case when nq.subject_user_id is not null then dc_first_name(nq.subject_user_id) end,
      'about_photo', case when nq.subject_user_id is not null then dc_photo(p_night, nq.subject_user_id) end));
  end if;
  if n.phase = 'write' and nq.id is not null then
    res := res || jsonb_build_object(
      'my_fake', (select display_text from dc_fakes where nq_id = nq.id and user_id = uid),
      'done', (select count(*) from dc_fakes f where f.nq_id = nq.id and f.kind = 'player'),
      'of', (select count(*) from dc_active(nq.id)));
  elsif n.phase = 'vote' and nq.id is not null then
    res := res || jsonb_build_object(
      'options', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'text', f.display_text) order by o.ord), '[]')
                    from dc_vote_sets s, unnest(s.options) with ordinality o(id, ord) join dc_fakes f on f.id = o.id
                   where s.nq_id = nq.id and s.user_id = uid and not f.hidden),
      'my_vote', (select fake_id from dc_votes where nq_id = nq.id and user_id = uid),
      'done', (select count(*) from dc_votes where nq_id = nq.id),
      'of', (select count(*) from dc_vote_sets where nq_id = nq.id));
  elsif n.phase = 'reveal' and nq.id is not null then
    res := res || jsonb_build_object(
      'reveal', dc_reveal(nq.id),
      'my_points', (select points from dc_points where nq_id = nq.id and user_id = uid),
      'my_vote', (select fake_id from dc_votes where nq_id = nq.id and user_id = uid));
  end if;
  if n.phase in ('break', 'scores', 'halflie', 'final', 'reveal') or n.status in ('lobby', 'scheduled') then
    res := res || jsonb_build_object('leaderboard', dc_leaderboard(p_night, 10));
  end if;
  if n.phase in ('break', 'scores', 'halflie') and n.status in ('live', 'paused') then
    res := res || jsonb_build_object('next_round', n.round_no + 1,
      'next_mult', coalesce(dc_set(n, 'dc_mult_r' || (n.round_no + 1)), n.round_no + 1),
      'my_rank', (select r.rk from (select user_id, row_number() over (order by score desc, fooled_total desc, joined_at, user_id) rk
                                      from dc_players where night_id = p_night and left_at is null) r where r.user_id = uid));
  end if;
  if n.phase = 'break' and n.status = 'live' and me.user_id is not null and me.left_at is null then
    res := res || jsonb_build_object('half_lie', dc_half_options(n, uid));
  end if;
  if n.phase = 'halflie' then
    res := res || jsonb_build_object('half_winners', dc_half_winners(n));
  end if;
  -- People you've fooled (lobby and final screen).
  if me.user_id is not null and me.left_at is null and (n.status in ('lobby', 'scheduled', 'finished')) then
    fa := dc_fooled_all(uid);
    res := res || jsonb_build_object('fooled', jsonb_build_object(
      'all', fa, 'tonight', me.fooled_total, 'next', dc_fool_next(fa), 'to_next', dc_fool_next(fa) - fa,
      'test_venue', v.test_owner is not null,
      'passed', case when n.status = 'finished' and v.test_owner is null then dc_fool_passed(fa - me.fooled_total, fa) end));
  end if;
  if n.phase in ('lobby', 'break') or n.status in ('lobby', 'scheduled') then
    res := res || jsonb_build_object('promo', n.promo_text,
      'optins', (select count(*) from dc_players where night_id = p_night and prompt_id is not null),
      'optin_goal', dc_set(n, 'dc_r3_min_optins'),
      'prompts', case when coalesce(n.round_no, 0) < n.rounds then (select coalesce(jsonb_agg(jsonb_build_object('id', pr.id, 'text', replace(replace(replace(pr.prompt, '{name}''s', 'your'), '{name} has', 'you have'), '{name}', 'you')) order by pr.sort, pr.id), '[]')
                                                 from dc_prompts pr where pr.active
                                                  and not exists (select 1 from dc_players pp join dc_nights o on o.id = pp.night_id
                                                                   where pp.user_id = uid and pp.prompt_id = pr.id and o.id <> n.id
                                                                     and coalesce(o.root_night_id, o.id) = coalesce(n.root_night_id, n.id))) end,
      'rematch_of', n.parent_night_id, 'after_dark_requested', n.ad_requested);
  end if;
  if n.status = 'finished' then
    res := res || jsonb_build_object(
      'winner', dc_label(p_night, n.winner_user_id),
      'title', case when n.winner_user_id is not null then 'Best Liar at ' || v.name end,
      'top', (select coalesce(jsonb_agg(jsonb_build_object('place', place, 'name', dc_label(p_night, user_id), 'score', score) order by place), '[]')
                from dc_players where night_id = p_night and place <= 3),
      'best_lie', (select jsonb_build_object('text', f.display_text, 'fooled', x.n)
                     from dc_fakes f join lateral (select count(*) n from dc_votes vt where vt.fake_id = coalesce(f.merged_into, f.id)) x on true
                     join dc_night_questions q2 on q2.id = f.nq_id
                    where q2.night_id = p_night and f.user_id = uid and f.kind = 'player' and not f.hidden and x.n > 0
                    order by x.n desc, f.created_at limit 1),
      'badge_earned', me.place <= 3,
      -- City league: where this player stands this month (when the league is shown, or for staff).
      'league', (select jsonb_build_object('market', k.name, 'rank', l.rank,
                          'of', (select count(*) from dc_league o where o.market_id = l.market_id and o.month = l.month and o.kind = 'player'))
                   from dc_league l join markets k on k.id = l.market_id
                  where l.market_id = n.market_id and l.month = date_trunc('month', n.local_date)::date and l.kind = 'player'
                    and l.user_id = uid and n.parent_night_id is null
                    and (dc_league_visible(l.market_id, l.month) or is_admin())),
      'rematch', dc_rematch_info(n, uid));
  end if;
  return res;
end $$;

create or replace function dc_tv(p_code text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  v venues;
  nq dc_night_questions;
  res jsonb;
begin
  select * into n from dc_nights where room_code = upper(trim(p_code))
   order by (status in ('finished', 'cancelled')), starts_at desc limit 1;
  if not found then return null; end if;
  perform dc_touch(n.id);
  select * into n from dc_nights where id = n.id;
  select * into v from venues where id = n.venue_id;
  select * into nq from dc_night_questions where id = n.current_nq_id;
  res := jsonb_build_object('night_id', n.id, 'venue', v.name, 'venue_id', n.venue_id, 'room_code', n.room_code, 'starts_at', n.starts_at,
    'status', n.status, 'phase', n.phase, 'round', n.round_no, 'q', n.q_no, 'ends_at', n.phase_ends_at,
    'rounds', n.rounds, 'rematch_of', n.parent_night_id,
    'paused_remaining_ms', n.paused_remaining_ms, 'server_now', dc_now(), 'promo', n.promo_text,
    'players', (select count(*) from dc_players where night_id = n.id and left_at is null),
    'league', dc_league_brief(n.venue_id),
    'promos', dc_promo_info(n));
  if n.status in ('scheduled', 'lobby') then
    res := res || jsonb_build_object('names', (select coalesce(jsonb_agg(dc_label(n.id, user_id) order by joined_at), '[]')
                                                 from dc_players where night_id = n.id and left_at is null),
                                     'people', (select coalesce(jsonb_agg(jsonb_build_object('name', dc_label(n.id, user_id),
                                                   'photo', dc_photo(n.id, user_id)) order by joined_at), '[]')
                                                 from dc_players where night_id = n.id and left_at is null));
  end if;
  if n.phase in ('write', 'vote', 'reveal') and nq.id is not null then
    res := res || jsonb_build_object('question', nq.question_text, 'multiplier', nq.multiplier,
      'about', case when nq.subject_user_id is not null then dc_first_name(nq.subject_user_id) end,
      'about_photo', case when nq.subject_user_id is not null then dc_photo(n.id, nq.subject_user_id) end,
      'done', case n.phase when 'write' then (select count(*) from dc_fakes where nq_id = nq.id and kind = 'player')
                           when 'vote' then (select count(*) from dc_votes where nq_id = nq.id) end,
      'of', case n.phase when 'write' then (select count(*) from dc_active(nq.id))
                         when 'vote' then (select count(*) from dc_vote_sets where nq_id = nq.id) end);
  end if;
  if n.phase = 'reveal' and nq.id is not null then res := res || jsonb_build_object('reveal', dc_reveal(nq.id)); end if;
  if n.phase in ('break', 'scores', 'halflie', 'final') then res := res || jsonb_build_object('leaderboard', dc_leaderboard(n.id, 10)); end if;
  if n.phase in ('break', 'scores', 'halflie') then
    res := res || jsonb_build_object('next_round', n.round_no + 1,
      'next_mult', coalesce(dc_set(n, 'dc_mult_r' || (n.round_no + 1)), n.round_no + 1));
  end if;
  if n.phase = 'halflie' then res := res || jsonb_build_object('half_winners', dc_half_winners(n)); end if;
  if n.status = 'finished' then
    res := res || jsonb_build_object('top', (select coalesce(jsonb_agg(jsonb_build_object('place', place, 'name', dc_label(n.id, user_id), 'score', score) order by place), '[]')
                                               from dc_players where night_id = n.id and place <= 3),
                                     'title', case when n.winner_user_id is not null then 'Best Liar at ' || v.name end,
                                     'rematch', dc_rematch_info(n, null));
  end if;
  return res;
end $$;
