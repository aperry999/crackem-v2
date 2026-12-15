-- Don't Crack rematch (Aubrey, Dec 15).
--
-- After the final screen, if the night allows rematches (set when scheduling; default from
-- dc_rematch_on), players vote "Play again?" for dc_rematch_window_secs. At the decision point
-- (dc_rematch_decide_secs before the window ends):
--   * enough Yes votes (dc_rematch_min_yes) and the rematch would end before the brewery closes
--     (venue hours; skipped when hours are unknown) -> a new night: parent_night_id = this one, same
--     venue, mode and room code (so the TV follows), dc_rematch_rounds rounds, free and not billed.
--     Its lobby opens now, every Yes voter is joined, their photos are copied to the new night's
--     path (dc-photo-copy Edge Function, Storage API), and it starts when the window ends.
--   * otherwise "Thanks for playing" and the night is over.
-- At most dc_rematch_max rematches per original night (root_night_id).
-- After dark rematch: only when dc_after_dark_rematch = 1 and the night is Family. Yes voters also
-- answer "Make the rematch After dark?"; all must say yes (no answer counts as no). Then an admin
-- is asked to approve (email + staff screen). No approval before the start = Family.
-- The decision runs from dc_advance, which the TV and phones call when the timer is due.

insert into app_config (key, value) values
  ('dc_rematch_on', '1'), ('dc_rematch_window_secs', '600'), ('dc_rematch_decide_secs', '300'),
  ('dc_rematch_min_yes', '5'), ('dc_rematch_rounds', '3'), ('dc_rematch_max', '1'), ('dc_after_dark_rematch', '0')
on conflict (key) do nothing;

alter table dc_nights add column if not exists rounds int not null default 3;
alter table dc_nights add column if not exists parent_night_id bigint references dc_nights(id) on delete set null;
alter table dc_nights add column if not exists root_night_id bigint references dc_nights(id) on delete set null;
alter table dc_nights add column if not exists rematch_allowed boolean not null default true;
alter table dc_nights add column if not exists rematch_state text check (rematch_state in ('voting', 'created', 'declined'));
alter table dc_nights add column if not exists rematch_reason text;
alter table dc_nights add column if not exists rematch_decide_at timestamptz;
alter table dc_nights add column if not exists rematch_ends_at timestamptz;
alter table dc_nights add column if not exists rematch_night_id bigint references dc_nights(id) on delete set null;
alter table dc_nights add column if not exists ad_requested boolean not null default false;
alter table dc_nights add column if not exists ad_approved_by uuid references auth.users(id) on delete set null;
alter table dc_nights add column if not exists ad_approved_at timestamptz;
create index if not exists dc_nights_root on dc_nights (root_night_id);

alter table dc_players drop constraint if exists dc_players_join_method_check;
alter table dc_players add constraint dc_players_join_method_check check (join_method in ('geofence', 'room_code', 'rematch'));

create table if not exists dc_rematch_votes (
  night_id   bigint not null references dc_nights(id) on delete cascade,
  user_id    uuid not null references auth.users(id) on delete cascade,
  yes        boolean not null,
  after_dark boolean,
  voted_at   timestamptz not null default now(),
  primary key (night_id, user_id)
);
alter table dc_rematch_votes enable row level security;   -- read and written only through the functions below

-- How long a night of p_rounds rounds runs with this night's timings, in seconds.
create or replace function dc_night_secs(p_night dc_nights, p_rounds int) returns numeric
language sql stable security definer set search_path = public as $$
  select p_rounds * 5 * (dc_set(p_night, 'dc_write_secs') + dc_set(p_night, 'dc_vote_secs') + dc_set(p_night, 'dc_reveal_secs'))
         + greatest(p_rounds - 1, 0) * dc_set(p_night, 'dc_break_secs');
$$;

-- What a screen shows about the rematch after the final screen (p_uid null for the TV).
create or replace function dc_rematch_info(p_night dc_nights, p_uid uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when p_night.rematch_state is null then null else jsonb_build_object(
    'state', p_night.rematch_state, 'reason', p_night.rematch_reason,
    'decide_at', p_night.rematch_decide_at, 'starts_at', p_night.rematch_ends_at,
    'yes', (select count(*) from dc_rematch_votes r join dc_players p on p.night_id = r.night_id and p.user_id = r.user_id
             where r.night_id = p_night.id and r.yes and p.left_at is null),
    'need', dc_set(p_night, 'dc_rematch_min_yes'),
    'night_id', p_night.rematch_night_id,
    'after_dark_allowed', dc_set(p_night, 'dc_after_dark_rematch') = 1 and p_night.mode = 'family',
    'can_vote', p_uid is not null and exists (select 1 from dc_players where night_id = p_night.id and user_id = p_uid and left_at is null),
    'my_vote', (select yes from dc_rematch_votes where night_id = p_night.id and user_id = p_uid),
    'my_after_dark', (select after_dark from dc_rematch_votes where night_id = p_night.id and user_id = p_uid),
    'in_rematch', p_night.rematch_night_id is not null and exists (
      select 1 from dc_players where night_id = p_night.rematch_night_id and user_id = p_uid and left_at is null)) end;
$$;

-- "Play again?" Yes/No, and (Yes voters, when allowed) "Make it After dark?". Changeable until the decision.
create or replace function dc_rematch_vote(p_night bigint, p_yes boolean, p_after_dark boolean default null) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare uid uuid := auth.uid(); n dc_nights;
begin
  perform dc_touch(p_night);
  select * into n from dc_nights where id = p_night;
  if uid is null then return jsonb_build_object('ok', false, 'reason', 'signed_out'); end if;
  if not exists (select 1 from dc_players where night_id = p_night and user_id = uid and left_at is null) then
    return jsonb_build_object('ok', false, 'reason', 'not_joined');
  end if;
  if n.status <> 'finished' or n.rematch_state is distinct from 'voting' then
    return jsonb_build_object('ok', false, 'reason', 'closed');
  end if;
  insert into dc_rematch_votes (night_id, user_id, yes, after_dark, voted_at)
  values (p_night, uid, coalesce(p_yes, false),
          case when coalesce(p_yes, false) and dc_set(n, 'dc_after_dark_rematch') = 1 and n.mode = 'family' then p_after_dark end, now())
  on conflict (night_id, user_id) do update set yes = excluded.yes, after_dark = excluded.after_dark, voted_at = now();
  perform dc_notify(p_night, 'rematch', jsonb_build_object('yes', dc_rematch_info(n, null)->'yes'));
  return jsonb_build_object('ok', true);
end $$;

-- The decision point. Called by dc_advance once, under the night's row lock.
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
  ends_at := start_at + dc_night_secs(n, dc_set(n, 'dc_rematch_rounds')::int) * interval '1 second';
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
    perform email_aubrey('Approve an After dark Don''t Crack rematch at ' || v.name,
      'Every player who voted for the rematch at ' || v.name || ' (night ' || rid || ') asked for After dark. '
      || 'It starts at ' || to_char(start_at at time zone venue_tz(v.id), 'HH12:MI AM') || ' local time and stays Family unless '
      || 'you approve it before then: Crackem app > You > Don''t Crack staff > the rematch > Approve After dark.');
  end if;
  perform dc_notify(p_night, 'rematch', jsonb_build_object('state', 'created', 'night_id', rid));
  return 'rematch_created';
end $$;

-- Staff approve (or turn down) an After dark rematch before it starts.
create or replace function dc_approve_after_dark(p_night bigint, p_ok boolean default true) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare n dc_nights;
begin
  select * into n from dc_nights where id = p_night for update;
  if not found or not dc_can_manage(n.venue_id) then raise exception 'not allowed'; end if;
  if not n.ad_requested or n.parent_night_id is null then return jsonb_build_object('ok', false, 'reason', 'not_requested'); end if;
  if n.status not in ('scheduled', 'lobby') then return jsonb_build_object('ok', false, 'reason', 'started'); end if;
  update dc_nights set mode = case when coalesce(p_ok, true) then 'after_dark' else 'family' end,
         ad_approved_by = case when coalesce(p_ok, true) then auth.uid() end,
         ad_approved_at = case when coalesce(p_ok, true) then now() end,
         ad_requested = coalesce(p_ok, true)
   where id = p_night;
  perform dc_notify(p_night, 'state', jsonb_build_object('mode', case when coalesce(p_ok, true) then 'after_dark' else 'family' end));
  return jsonb_build_object('ok', true);
end $$;

-- For dc-photo-copy (service role): rematch players whose photo from the night before still needs copying.
create or replace function dc_rematch_photo_jobs(p_night bigint) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('user_id', p.user_id, 'from', o.photo_path,
                                               'to', p.night_id || '/' || p.user_id || '.jpg')), '[]')
    from dc_players p join dc_nights n on n.id = p.night_id
    join dc_players o on o.night_id = n.parent_night_id and o.user_id = p.user_id
   where p.night_id = p_night and p.photo_path is null and p.left_at is null
     and o.photo_path is not null and not o.photo_hidden and n.photos_purged_at is null
     and n.status in ('lobby', 'live', 'paused');
$$;

create or replace function dc_rematch_photo_done(p_night bigint, p_user uuid) returns void
language plpgsql volatile security definer set search_path = public as $$
declare path text := p_night || '/' || p_user || '.jpg';
begin
  if not exists (select 1 from storage.objects where bucket_id = 'dc-photos' and name = path) then
    raise exception 'no file at %', path;
  end if;
  update dc_players set photo_path = path, photo_key = substr(replace(gen_random_uuid()::text, '-', ''), 1, 18)
   where night_id = p_night and user_id = p_user and photo_path is null;
  perform dc_notify(p_night, 'photos', '{}'::jsonb);
end $$;

create or replace function dc_snapshot(p_venue text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_object_agg(k, dc_cfg(k, p_venue))
    from unnest(array['dc_write_secs','dc_vote_secs','dc_reveal_secs','dc_break_secs','dc_grace_secs',
      'dc_submit_grace_secs','dc_mult_r1','dc_mult_r2','dc_mult_r3','dc_pts_truth','dc_pts_fooled',
      'dc_show_all_max','dc_vote_set_size','dc_min_options','dc_min_players','dc_cancel_after_mins',
      'dc_lobby_open_mins','dc_r3_min_optins','dc_rate_cents','dc_free_under','dc_cap_cents',
      'dc_rematch_on','dc_rematch_window_secs','dc_rematch_decide_secs','dc_rematch_min_yes','dc_rematch_rounds',
      'dc_rematch_max','dc_after_dark_rematch']) k;
$$;

create or replace function dc_touch(p_night bigint) returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  if exists (select 1 from dc_nights where id = p_night
               and (status in ('scheduled', 'lobby', 'live') or (status = 'finished' and rematch_state = 'voting'))
               and phase_ends_at is not null and phase_ends_at <= dc_now()) then
    perform dc_advance(p_night);
  end if;
end $$;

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
      update dc_nights set phase = 'break', phase_ends_at = dc_now() + ((dc_set(n, 'dc_break_secs')) * interval '1 second')
       where id = p_night;
      return 'break';
    else
      perform dc_finish(p_night);
      return 'final';
    end if;
  elsif n.phase = 'break' then
    if n.round_no + 1 = 3 then perform dc_pick_featured(p_night); end if;
    perform dc_open_question(p_night, n.round_no + 1, 1);
    return 'write';
  end if;
  return 'noop';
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
  for r in select user_id from dc_players where night_id = p_night and place <= 3 loop
    perform award_badges(r.user_id);
  end loop;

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
  if n.round_no >= 3 or n.status in ('finished', 'cancelled') then return jsonb_build_object('ok', false, 'reason', 'too_late'); end if;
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
    'paused_remaining_ms', n.paused_remaining_ms, 'server_now', dc_now(), 'promo', n.promo_text,
    'players', (select count(*) from dc_players where night_id = n.id and left_at is null));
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
  if n.phase in ('break', 'final') then res := res || jsonb_build_object('leaderboard', dc_leaderboard(n.id, 10)); end if;
  if n.status = 'finished' then
    res := res || jsonb_build_object('top', (select coalesce(jsonb_agg(jsonb_build_object('place', place, 'name', dc_label(n.id, user_id), 'score', score) order by place), '[]')
                                               from dc_players where night_id = n.id and place <= 3),
                                     'title', case when n.winner_user_id is not null then 'Best Liar at ' || v.name end,
                                     'rematch', dc_rematch_info(n, null));
  end if;
  return res;
end $$;

create or replace function dc_schedule_night(p_venues text[], p_local_start timestamp, p_mode text,
                                             p_promo text, p_no_charge boolean, p_rematch boolean default null) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  vid text;
  v venues;
  st timestamptz;
  nid bigint;
  ids bigint[] := '{}';
begin
  foreach vid in array p_venues loop
    if not dc_can_manage(vid) then raise exception 'not allowed'; end if;
    select * into v from venues where id = vid;
    if not found then raise exception 'unknown venue %', vid; end if;
    st := p_local_start at time zone venue_tz(vid);
    insert into dc_nights (venue_id, market_id, starts_at, local_date, mode, promo_text, room_code, no_charge,
                           status, phase, phase_ends_at, created_by, rematch_allowed)
    values (vid, v.market_id, st, venue_local_date(vid, st), coalesce(p_mode, 'family'), nullif(trim(coalesce(p_promo, '')), ''),
            dc_new_room_code(), coalesce(p_no_charge, false), 'scheduled', 'lobby',
            st - ((dc_cfg('dc_lobby_open_mins', vid)) * interval '1 minute'), auth.uid(),
            coalesce(p_rematch, dc_cfg('dc_rematch_on', vid) = 1))
    returning id into nid;
    if v.test_owner is null then
      insert into events (id, venue_id, market_id, title, category, event_date, starts_at, ends_at, source)
      values ('dc-' || nid, vid, v.market_id, 'Don''t Crack game night', 'games', venue_local_date(vid, st), st,
              st + interval '1 hour', 'crackem')
      on conflict (id) do nothing;
      update dc_nights set event_id = 'dc-' || nid where id = nid;
    end if;
    ids := ids || nid;
  end loop;
  return jsonb_build_object('ok', true, 'ids', to_jsonb(ids));
end $$;

create or replace function dc_admin_nights(p_market text default null, p_status text default null) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare r record;
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  for r in select id from dc_nights where (status in ('scheduled', 'lobby', 'live') or (status = 'finished' and rematch_state = 'voting'))
                                      and phase_ends_at <= dc_now() loop
    perform dc_advance(r.id);
  end loop;
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'id', n.id, 'venue', v.name, 'venue_id', n.venue_id, 'market_id', n.market_id, 'market', m.name,
      'starts_at', n.starts_at, 'tz', venue_tz(n.venue_id), 'status', n.status, 'phase', n.phase,
      'round', n.round_no, 'q', n.q_no, 'ends_at', n.phase_ends_at, 'room_code', n.room_code, 'mode', n.mode,
      'problem', n.problem, 'no_charge', n.no_charge, 'rematch_of', n.parent_night_id,
      'after_dark_requested', n.ad_requested and n.status in ('scheduled', 'lobby') and n.mode = 'family',
      'players', (select count(*) from dc_players p where p.night_id = n.id),
      'bill_cents', (select amount_cents from dc_bills b where b.night_id = n.id))
    order by (n.status in ('finished', 'cancelled')), n.starts_at), '[]')
    from dc_nights n join venues v on v.id = n.venue_id join markets m on m.id = n.market_id
   where (p_market is null or n.market_id = p_market) and (p_status is null or n.status = p_status)
     and (n.status not in ('finished', 'cancelled') or n.starts_at > now() - interval '60 days'));
end $$;

create or replace function admin_kpis(p_from timestamptz, p_to timestamptz) returns jsonb
language sql stable security definer set search_path = public as $$
  with staff as (select user_id from admins),
  real_venues as (select id, market_id from venues where test_owner is null),
  ci as (
    select c.* , v.market_id from checkins c join real_venues v on v.id = c.venue_id
     where c.status = 'confirmed' and c.confirmed_at >= p_from and c.confirmed_at < p_to
       and c.user_id not in (select user_id from staff)),
  started as (
    select c.* from checkins c join real_venues v on v.id = c.venue_id
     where c.created_at >= p_from and c.created_at < p_to and c.user_id not in (select user_id from staff)),
  tr as (
    select r.* from trivia_rounds r join real_venues v on v.id = r.venue_id
     where r.finished_at >= p_from and r.finished_at < p_to and r.user_id not in (select user_id from staff)),
  ck as (
    select p.* from crackit_plays p
     where p.started_at >= p_from and p.started_at < p_to and p.user_id not in (select user_id from staff)
       and (p.venue_id is null or p.venue_id in (select id from real_venues))),
  sp as (
    select s.* from spin_results s join real_venues v on v.id = s.venue_id
     where s.spun_at >= p_from and s.spun_at < p_to and s.user_id not in (select user_id from staff)),
  dn as (
    select n.* from dc_nights n join real_venues v on v.id = n.venue_id
     where n.status = 'finished' and n.finished_at >= p_from and n.finished_at < p_to
       and n.parent_night_id is null),          -- rematches aren't counted as nights
  dp as (select p.* from dc_players p join dn on dn.id = p.night_id where not p.is_admin),
  rep as (
    select r.* from venue_reports r
     where r.created_at >= p_from and r.created_at < p_to and r.user_id not in (select user_id from staff)),
  active as (
    select user_id from ci union select user_id from tr union select user_id from ck
    union select user_id from sp union select user_id from dp union select user_id from rep),
  ci_users as (select user_id, count(*) n from ci group by 1)
  select jsonb_build_object(
    'new_accounts', (select count(*) from profiles where created_at >= p_from and created_at < p_to
                       and id not in (select user_id from staff)),
    'total_accounts', (select count(*) from profiles where created_at < p_to and id not in (select user_id from staff)),
    'active_users', (select count(*) from active),
    'checkins', (select count(*) from ci),
    'checkin_users', (select count(*) from ci_users),
    'repeat_users', (select count(*) from ci_users where n >= 2),
    'checkin_venues', (select count(distinct venue_id) from ci),
    'checkins_auto', (select count(*) from ci where method in ('auto', 'departure')),
    'checkins_tap', (select count(*) from ci where method = 'tap'),
    'checkins_started', (select count(*) from started),
    'first_checkins', (select count(distinct user_id) from ci where not exists (
                         select 1 from checkins o where o.user_id = ci.user_id and o.status = 'confirmed' and o.confirmed_at < p_from)),
    'checkins_by_market', (select coalesce(jsonb_object_agg(market_id, n), '{}') from
                             (select coalesce(m.name, ci.market_id) market_id, count(*) n from ci left join markets m on m.id = ci.market_id group by 1) x),
    'top_venues', (select coalesce(jsonb_agg(jsonb_build_object('venue', v.name, 'checkins', x.n) order by x.n desc, v.name), '[]')
                     from (select venue_id, count(*) n from ci group by 1 order by 2 desc limit 5) x join venues v on v.id = x.venue_id),
    'trivia_rounds', (select count(*) from tr),
    'trivia_players', (select count(distinct user_id) from tr),
    'trivia_venues', (select count(distinct venue_id) from tr),
    'trivia_avg_correct', (select round(avg(correct), 1) from tr),
    'crackit_plays', (select count(*) from ck),
    'crackit_players', (select count(distinct user_id) from ck),
    'crackit_solved', (select count(*) from ck where solved),
    'spins', (select count(*) from sp),
    'spin_prizes', (select count(*) from sp where is_prize),
    'spin_prizes_redeemed', (select count(*) from sp where is_prize and redeemed_at is not null),
    'incentive_redemptions', (select count(*) from incentive_redemptions r
                                where r.redeemed_at >= p_from and r.redeemed_at < p_to and r.user_id not in (select user_id from staff)),
    'dc_nights', (select count(*) from dn),
    'dc_players', (select count(*) from dp),
    'reports', (select count(*) from rep),
    'breweries_added', (select count(*) from venues where created_at >= p_from and created_at < p_to
                          and added_by is not null and added_by not in (select user_id from staff)),
    'plus_active', (select count(*) from plus_members where status = 'active' and coalesce(valid_until, p_to) >= p_to),
    'staff_checkins', (select count(*) from checkins c where c.status = 'confirmed' and c.confirmed_at >= p_from
                         and c.confirmed_at < p_to and c.user_id in (select user_id from staff)),
    'staff_trivia_rounds', (select count(*) from trivia_rounds r where r.finished_at >= p_from and r.finished_at < p_to
                              and r.user_id in (select user_id from staff))
  );
$$;

drop function if exists dc_schedule_night(text[], timestamp, text, text, boolean);
revoke all on function dc_night_secs(dc_nights, int), dc_rematch_info(dc_nights, uuid), dc_rematch_vote(bigint, boolean, boolean),
  dc_rematch_decide(bigint), dc_approve_after_dark(bigint, boolean), dc_rematch_photo_jobs(bigint), dc_rematch_photo_done(bigint, uuid),
  dc_schedule_night(text[], timestamp, text, text, boolean, boolean) from public, anon, authenticated;
grant execute on function dc_rematch_vote(bigint, boolean, boolean), dc_approve_after_dark(bigint, boolean),
  dc_schedule_night(text[], timestamp, text, text, boolean, boolean) to authenticated;
grant execute on function dc_rematch_photo_jobs(bigint), dc_rematch_photo_done(bigint, uuid) to service_role;
