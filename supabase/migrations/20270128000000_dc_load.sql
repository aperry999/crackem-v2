-- Liebation network and load fixes before multi-venue nights (Aubrey, Dec 21).
-- 1. dc_state says whether this phone is one of the night's 3 advancers.
-- 2. dc_notify also sends each event to a public TV topic dc_tv:<room code>, so the TV page can
--    listen instead of polling every 2 seconds. Payloads are counts and phase names only, and
--    anyone with the room code can already read dc_tv.
-- 3. A backstop job every 5 seconds advances any night more than 5 seconds overdue.
-- 4. "x of y wrote/voted" progress goes out at most once every 3 seconds per night (plus always the
--    last one), instead of once per answer: in a 40-player room each answer was 40 deliveries.
--    Answers are now counted under a lock on the night, so the last answer always ends the phase
--    early (two answers at the same instant could each miss the other before).
-- 5. dc_pick_question counts "seen by players here" in one pass instead of once per candidate
--    question, so opening a question stays fast as the Liebrary grows. Same rules, same order.
-- 6. Bug found while testing: dc_finish gave out badges before marking the night finished, so a
--    player's first top-3 finish didn't earn Straight Face until their next badge check.

alter table dc_nights add column if not exists progress_at timestamptz;

create or replace function dc_maybe_end_early(p_nq bigint) returns void
language plpgsql volatile security definer set search_path = public as $$
declare
  nq dc_night_questions; n dc_nights; need int; got int;
begin
  select * into nq from dc_night_questions where id = p_nq;
  -- Lock the night so answers arriving together are counted one after another: otherwise the last
  -- two can each miss the other's answer, and neither ends the phase early or sends "all in".
  select * into n from dc_nights where id = nq.night_id for update;
  if n.status <> 'live' or n.current_nq_id <> p_nq then return; end if;
  if n.phase = 'write' then
    select count(*) into need from dc_active(p_nq);
    select count(*) into got from dc_fakes f where f.nq_id = p_nq and f.kind = 'player' and f.user_id in (select dc_active(p_nq));
  elsif n.phase = 'vote' then
    select count(*) into need from dc_vote_sets where nq_id = p_nq;
    select count(*) into got from dc_votes where nq_id = p_nq;
  else return;
  end if;
  -- At most one progress message every 3 seconds per night (the update below lets only one of
  -- several answers arriving together through), but always the one that completes the room.
  if got >= need then
    perform dc_notify(n.id, 'progress', jsonb_build_object('phase', n.phase, 'done', got, 'of', need));
  else
    update dc_nights set progress_at = clock_timestamp()
     where id = n.id and (progress_at is null or progress_at < clock_timestamp() - interval '3 seconds');
    if found then
      perform dc_notify(n.id, 'progress', jsonb_build_object('phase', n.phase, 'done', got, 'of', need));
    end if;
  end if;
  if need > 0 and got >= need then
    update dc_nights set phase_ends_at = least(phase_ends_at, dc_now() + ((dc_set(n, 'dc_grace_secs')) * interval '1 second'))
     where id = n.id and phase = n.phase and current_nq_id = p_nq;
  end if;
end $$;

create or replace function dc_notify(p_night bigint, p_event text, p_payload jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  body jsonb := p_payload || jsonb_build_object('night_id', p_night, 'server_now', now());
  code text;
begin
  begin
    perform realtime.send(body, p_event, 'dc_night:' || p_night, true);
  exception when others then null;
  end;
  begin
    select room_code into code from dc_nights where id = p_night;
    if code is not null then
      perform realtime.send(body, p_event, 'dc_tv:' || code, false);
    end if;
  exception when others then null;
  end;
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
  if n.phase in ('break', 'final', 'reveal') or n.status in ('lobby', 'scheduled') then
    res := res || jsonb_build_object('leaderboard', dc_leaderboard(p_night, 10));
  end if;
  if n.phase in ('lobby', 'break') or n.status in ('lobby', 'scheduled') then
    res := res || jsonb_build_object('promo', n.promo_text,
      'optins', (select count(*) from dc_players where night_id = p_night and prompt_id is not null),
      'optin_goal', dc_set(n, 'dc_r3_min_optins'),
      'prompts', case when n.round_no < 3 then (select coalesce(jsonb_agg(jsonb_build_object('id', pr.id, 'text', replace(replace(replace(pr.prompt, '{name}''s', 'your'), '{name} has', 'you have'), '{name}', 'you')) order by pr.sort, pr.id), '[]')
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

create or replace function dc_pick_question(p_night dc_nights, p_kind text) returns dc_questions
language plpgsql volatile security definer set search_path = public as $$
declare q dc_questions;
begin
  perform pg_advisory_xact_lock(hashtextextended('dc_pick/' || p_night.market_id || '/' || p_night.local_date, 0));
  select x.* into q
    from dc_questions x
    left join (select s.question_id, count(*) as n
                 from dc_seen s join dc_players p on p.user_id = s.user_id
                where p.night_id = p_night.id
                group by s.question_id) seen on seen.question_id = x.id
   where x.status = 'approved' and x.kind = p_kind
     and (p_kind <> 'brewery' or x.venue_id = p_night.venue_id)
     and (p_kind <> 'local' or x.market_id = p_night.market_id)
     and (p_night.mode <> 'family' or x.family_safe)
     and not exists (select 1 from dc_night_questions nq join dc_nights o on o.id = nq.night_id
                      where nq.question_id = x.id
                        and (o.id = p_night.id
                             or (o.market_id = p_night.market_id and o.local_date = p_night.local_date
                                 and o.status <> 'cancelled')))
   order by coalesce(seen.n, 0), random()
   limit 1;
  return q;
end $$;

create or replace function dc_finish(p_night bigint) returns void
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  cnt int;
  r record;
begin
  select * into n from dc_nights where id = p_night;
  -- Eligible: a confirmed check-in here on the night's local date, or confirmed from 6 hours
  -- before the start to the end (a night that runs past midnight). Staff never place.
  update dc_players p set
    is_admin = exists (select 1 from admins a where a.user_id = p.user_id),
    eligible = p.left_at is null and not exists (select 1 from admins a where a.user_id = p.user_id)
               and (checked_in_today(p.user_id, n.venue_id, n.starts_at)
                    or exists (select 1 from checkins c where c.user_id = p.user_id and c.venue_id = n.venue_id
                                 and c.status = 'confirmed'
                                 and c.confirmed_at between n.starts_at - interval '6 hours' and greatest(dc_now(), now()))),
    place = null
   where p.night_id = p_night;
  update dc_players p set place = rk.pl
    from (select user_id, row_number() over (order by score desc, fooled_total desc, joined_at, user_id) pl
            from dc_players where night_id = p_night and eligible) rk
   where p.night_id = p_night and p.user_id = rk.user_id;
  update dc_nights set winner_user_id = (select user_id from dc_players where night_id = p_night and place = 1)
   where id = p_night;

  -- Bill: non-staff players who wrote at least one fake. Settings come from the night's snapshot.
  select count(distinct f.user_id) into cnt
    from dc_fakes f join dc_night_questions nq on nq.id = f.nq_id
    join dc_players p on p.night_id = nq.night_id and p.user_id = f.user_id
   where nq.night_id = p_night and f.kind = 'player' and not p.is_admin;
  -- A rematch is free and isn't billed: its bill row is $0 with no players counted.
  if n.parent_night_id is not null then cnt := 0; end if;
  insert into dc_bills (night_id, player_count, rate_cents, free_under, cap_cents, no_charge, amount_cents)
  values (p_night, cnt, dc_set(n, 'dc_rate_cents'), dc_set(n, 'dc_free_under'), dc_set(n, 'dc_cap_cents'),
          n.no_charge or n.parent_night_id is not null,
          case when n.no_charge or n.parent_night_id is not null or cnt < dc_set(n, 'dc_free_under') then 0
               else least(cnt * dc_set(n, 'dc_rate_cents'), dc_set(n, 'dc_cap_cents')) end)
  on conflict (night_id) do nothing;

  update dc_nights set status = 'finished', phase = 'final', phase_ends_at = null, finished_at = dc_now()
   where id = p_night;
  perform dc_league_night(p_night);   -- city league: this night's scores and the month's standings
  -- Badges after the night counts as finished, so tonight's top 3 finish counts (before, a first
  -- top-3 finish only showed up at the player's next badge check).
  for r in select user_id from dc_players where night_id = p_night and place <= 3 loop
    perform award_badges(r.user_id);
  end loop;
  -- Offer a rematch: allowed for this night, switched on, and the original night still has one left.
  if n.rematch_allowed and dc_set(n, 'dc_rematch_on') = 1
     and (select count(*) from dc_nights x where x.root_night_id = coalesce(n.root_night_id, n.id)) < dc_set(n, 'dc_rematch_max') then
    update dc_nights set rematch_state = 'voting',
           rematch_ends_at = dc_now() + (dc_set(n, 'dc_rematch_window_secs') * interval '1 second'),
           rematch_decide_at = dc_now() + ((dc_set(n, 'dc_rematch_window_secs') - dc_set(n, 'dc_rematch_decide_secs')) * interval '1 second'),
           phase_ends_at = dc_now() + ((dc_set(n, 'dc_rematch_window_secs') - dc_set(n, 'dc_rematch_decide_secs')) * interval '1 second')
     where id = p_night;
  end if;
end $$;

-- Advances every night whose clock ran out more than 5 seconds ago (same rule as dc_touch).
create or replace function dc_advance_overdue() returns int
language plpgsql volatile security definer set search_path = public as $$
declare
  r record;
  c int := 0;
begin
  for r in select id from dc_nights
            where (status in ('scheduled', 'lobby', 'live') or (status = 'finished' and rematch_state = 'voting'))
              and phase_ends_at is not null and phase_ends_at < dc_now() - interval '5 seconds'
            order by phase_ends_at
  loop
    begin
      perform dc_advance(r.id);
      c := c + 1;
    exception when others then
      raise warning 'dc_advance_overdue: night % failed: %', r.id, sqlerrm;
    end;
  end loop;
  return c;
end $$;
revoke execute on function dc_advance_overdue() from public, anon, authenticated;

select cron.unschedule('dc-advance-overdue') where exists (select 1 from cron.job where jobname = 'dc-advance-overdue');
select cron.schedule('dc-advance-overdue', '5 seconds', 'select public.dc_advance_overdue()');

-- The 5-second job adds ~17,000 run records a day to cron.job_run_details: keep 3 days of history.
select cron.unschedule('cron-history-cleanup') where exists (select 1 from cron.job where jobname = 'cron-history-cleanup');
select cron.schedule('cron-history-cleanup', '29 4 * * *', $$delete from cron.job_run_details where end_time < now() - interval '3 days'$$);
