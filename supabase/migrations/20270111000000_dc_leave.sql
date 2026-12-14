-- Don't Crack fixes from live testing (Aubrey, Dec 14).
--
-- 1. dc_set_photo failed on the live project: gen_random_bytes lives in the extensions schema
--    there (not public), so the call errored with "function does not exist", which the API
--    reports as 404. It now uses gen_random_uuid() (built into Postgres).
-- 2. Leaving a night (dc_leave):
--    * before the game starts: the player's row is deleted, so the TV count drops;
--    * once it has started: left_at is set. Score and fakes stay so past questions make sense,
--      but they're off the leaderboard, out of places, and out of the remaining questions.
--    * Either way their photo comes off every screen at once. The app deletes the file through
--      the Storage API, and the hourly cleanup removes any file no player points to.
--    * Rejoining the same night while it's running clears left_at; they play from the next question.

alter table dc_players add column if not exists left_at timestamptz;
alter table dc_players add column if not exists rejoined_at timestamptz;

-- Players may delete their own photo file (used when leaving or removing it).
drop policy if exists "dc photo delete own" on storage.objects;
create policy "dc photo delete own" on storage.objects for delete to authenticated
  using (bucket_id = 'dc-photos' and public.dc_photo_object_ok(name));

create or replace function dc_leave(p_night bigint) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  n dc_nights;
  me dc_players;
begin
  if uid is null then return jsonb_build_object('ok', false, 'reason', 'signed_out'); end if;
  select * into n from dc_nights where id = p_night for update;
  select * into me from dc_players where night_id = p_night and user_id = uid;
  if n.id is null or me.user_id is null or me.left_at is not null then
    return jsonb_build_object('ok', true, 'already', true);
  end if;
  if n.status in ('scheduled', 'lobby') then
    delete from dc_players where night_id = p_night and user_id = uid;
  elsif n.status in ('live', 'paused') then
    update dc_players set left_at = dc_now(), photo_path = null, photo_key = null
     where night_id = p_night and user_id = uid;
    -- An unused vote screen of theirs would keep the vote open for nobody.
    delete from dc_vote_sets s where s.nq_id = n.current_nq_id and s.user_id = uid
       and not exists (select 1 from dc_votes v where v.nq_id = s.nq_id and v.user_id = uid);
    if n.current_nq_id is not null then perform dc_maybe_end_early(n.current_nq_id); end if;
  else
    return jsonb_build_object('ok', true, 'over', true);
  end if;
  perform dc_notify(p_night, 'players', jsonb_build_object('count',
    (select count(*) from dc_players where night_id = p_night and left_at is null)));
  perform dc_notify(p_night, 'photos', '{}'::jsonb);
  return jsonb_build_object('ok', true, 'kept_score', n.status in ('live', 'paused'));
end $$;

-- For the cleanup function: photo files no player points to any more (left, removed, or never
-- recorded), older than 10 minutes so an upload in progress is never caught.
create or replace function dc_photo_orphans() returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(o.name order by o.name), '{}')
    from storage.objects o
   where o.bucket_id = 'dc-photos' and o.created_at < now() - interval '10 minutes'
     and not exists (select 1 from dc_players p where p.photo_path = o.name and p.left_at is null);
$$;

create or replace function dc_in_night(p_night bigint) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from dc_players where night_id = p_night and user_id = auth.uid() and left_at is null);
$$;

create or replace function dc_active(p_nq bigint) returns setof uuid
language sql stable security definer set search_path = public as $$
  select p.user_id from dc_players p join dc_night_questions nq on nq.night_id = p.night_id
   where nq.id = p_nq and p.joined_at <= nq.opened_at and p.user_id is distinct from nq.subject_user_id
     and p.left_at is null and (p.rejoined_at is null or p.rejoined_at <= nq.opened_at);
$$;

create or replace function dc_leaderboard(p_night bigint, p_limit int default 100) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by (x->>'rank')::int), '[]') from (
    select jsonb_build_object('rank', row_number() over (order by score desc, fooled_total desc, joined_at, user_id),
             'name', dc_label(p_night, user_id), 'score', score, 'place', place, 'me', user_id = auth.uid()) x
      from dc_players where night_id = p_night and left_at is null
     order by score desc, fooled_total desc, joined_at, user_id limit p_limit) t;
$$;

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
  insert into dc_bills (night_id, player_count, rate_cents, free_under, cap_cents, no_charge, amount_cents)
  values (p_night, cnt, dc_set(n, 'dc_rate_cents'), dc_set(n, 'dc_free_under'), dc_set(n, 'dc_cap_cents'), n.no_charge,
          case when n.no_charge or cnt < dc_set(n, 'dc_free_under') then 0
               else least(cnt * dc_set(n, 'dc_rate_cents'), dc_set(n, 'dc_cap_cents')) end)
  on conflict (night_id) do nothing;

  update dc_nights set status = 'finished', phase = 'final', phase_ends_at = null, finished_at = dc_now()
   where id = p_night;
end $$;

create or replace function dc_pick_featured(p_night bigint) returns void
language sql volatile security definer set search_path = public as $$
  update dc_players p set featured_order = f.n
    from (select user_id, row_number() over (order by random()) n from dc_players
           where night_id = p_night and left_at is null and prompt_id is not null and nullif(trim(prompt_answer), '') is not null) f
   where p.night_id = p_night and p.user_id = f.user_id and f.n <= 5;
$$;

create or replace function dc_my_night() returns bigint
language sql stable security definer set search_path = public as $$
  select p.night_id from dc_players p join dc_nights n on n.id = p.night_id
   where p.user_id = auth.uid() and p.left_at is null and n.status in ('lobby', 'live', 'paused') order by p.joined_at desc limit 1;
$$;

create or replace function dc_venue_nights(p_venue text) returns jsonb
language sql volatile security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', n.id, 'starts_at', n.starts_at, 'status', n.status, 'mode', n.mode,
           'joined', exists (select 1 from dc_players p where p.night_id = n.id and p.user_id = auth.uid() and p.left_at is null),
           'players', (select count(*) from dc_players p where p.night_id = n.id and p.left_at is null))
         order by n.starts_at), '[]')
    from dc_nights n
   where n.venue_id = p_venue and dc_visible(n)
     and (n.status in ('lobby', 'live', 'paused')
          or (n.status = 'scheduled' and n.starts_at < now() + interval '14 days')
          or (n.status = 'finished' and n.finished_at > now() - interval '3 hours'));
$$;

create or replace function dc_join(p_night bigint, p_lat double precision, p_lon double precision, p_room_code text,
                                   p_mocked boolean default false)
returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  n dc_nights;
  here boolean;
  method text;
  ci jsonb;
  cid bigint;
begin
  if uid is null then return jsonb_build_object('ok', false, 'reason', 'signed_out'); end if;
  perform dc_touch(p_night);
  select * into n from dc_nights where id = p_night;
  if not found or not dc_visible(n) then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if exists (select 1 from dc_players where night_id = p_night and user_id = uid and left_at is null) then
    return jsonb_build_object('ok', true, 'already', true);
  end if;
  -- Left earlier: back in while the night is still running, score kept, playing from the next question.
  if exists (select 1 from dc_players where night_id = p_night and user_id = uid and left_at is not null) then
    if n.status not in ('lobby', 'live', 'paused') then return jsonb_build_object('ok', false, 'reason', 'over'); end if;
    if exists (select 1 from dc_players p join dc_nights o on o.id = p.night_id
                where p.user_id = uid and o.id <> p_night and p.left_at is null and o.status in ('lobby', 'live', 'paused')) then
      return jsonb_build_object('ok', false, 'reason', 'in_other_night');
    end if;
    update dc_players set left_at = null, rejoined_at = dc_now() where night_id = p_night and user_id = uid;
    perform dc_notify(p_night, 'players', jsonb_build_object('count', (select count(*) from dc_players where night_id = p_night and left_at is null)));
    return jsonb_build_object('ok', true, 'rejoined', true);
  end if;
  if n.status not in ('lobby', 'live', 'paused') then
    return jsonb_build_object('ok', false, 'reason', case when n.status = 'scheduled' then 'not_open' else 'over' end,
                              'opens_at', n.starts_at - ((dc_set(n, 'dc_lobby_open_mins')) * interval '1 minute'));
  end if;
  if exists (select 1 from dc_players p join dc_nights o on o.id = p.night_id
              where p.user_id = uid and o.id <> p_night and p.left_at is null and o.status in ('lobby', 'live', 'paused')) then
    return jsonb_build_object('ok', false, 'reason', 'in_other_night');
  end if;
  here := coalesce(trivia_here(n.venue_id, p_lat, p_lon), false);
  if here then method := 'geofence';
  elsif upper(trim(coalesce(p_room_code, ''))) = n.room_code then method := 'room_code';
  else return jsonb_build_object('ok', false, 'reason', case when nullif(trim(coalesce(p_room_code, '')), '') is null
                                                          then 'too_far' else 'bad_code' end);
  end if;

  -- Start a check-in here if they have none today (needs the phone at the brewery).
  if here and not checked_in_today(uid, n.venue_id)
     and not exists (select 1 from checkins where user_id = uid and venue_id = n.venue_id and status = 'pending'
                       and created_at > now() - interval '3 hours') then
    begin
      ci := check_in(n.venue_id, p_lat, p_lon, coalesce(p_mocked, false));
      cid := (ci->>'checkin_id')::bigint;
    exception when others then ci := null;
    end;
  end if;
  if cid is null then
    select id into cid from checkins where user_id = uid and venue_id = n.venue_id
       and (status = 'pending' or checked_in_today(uid, n.venue_id)) order by created_at desc limit 1;
  end if;

  insert into dc_players (night_id, user_id, joined_at, join_method, checkin_id, is_admin)
  values (p_night, uid, dc_now(), method, cid, exists (select 1 from admins where user_id = uid))
  on conflict do nothing;
  -- Past the start time and now enough players: start at the next tick.
  if n.status = 'lobby' and dc_now() >= n.starts_at then
    update dc_nights set phase_ends_at = least(phase_ends_at, dc_now()) where id = p_night;
  end if;
  perform dc_notify(p_night, 'players', jsonb_build_object('count', (select count(*) from dc_players where night_id = p_night and left_at is null)));
  return jsonb_build_object('ok', true, 'method', method, 'checkin', ci);
end $$;

create or replace function dc_photo_object_ok(p_name text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare m text[];
begin
  m := regexp_match(coalesce(p_name, ''), '^([0-9]{1,18})/([0-9a-f-]{36})\.jpg$');
  if m is null or auth.uid() is null or m[2] <> auth.uid()::text then return false; end if;
  return exists (select 1 from dc_players p join dc_nights n on n.id = p.night_id
                  where p.night_id = m[1]::bigint and p.user_id = auth.uid() and p.left_at is null
                    and n.status in ('lobby', 'live', 'paused') and n.photos_purged_at is null);
end $$;

create or replace function dc_set_photo(p_night bigint, p_on boolean default true) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  path text := p_night || '/' || uid || '.jpg';
begin
  if uid is null then return jsonb_build_object('ok', false, 'reason', 'signed_out'); end if;
  if not exists (select 1 from dc_players where night_id = p_night and user_id = uid) then
    return jsonb_build_object('ok', false, 'reason', 'not_joined');
  end if;
  if p_on then
    if not dc_photo_object_ok(path) then return jsonb_build_object('ok', false, 'reason', 'over'); end if;
    if not exists (select 1 from storage.objects where bucket_id = 'dc-photos' and name = path) then
      return jsonb_build_object('ok', false, 'reason', 'no_upload');
    end if;
    update dc_players set photo_path = path, photo_key = substr(replace(gen_random_uuid()::text, '-', ''), 1, 18)
     where night_id = p_night and user_id = uid;
  else
    update dc_players set photo_path = null, photo_key = null where night_id = p_night and user_id = uid;
  end if;
  perform dc_notify(p_night, 'photos', '{}'::jsonb);
  return jsonb_build_object('ok', true, 'photo', dc_photo(p_night, uid));
end $$;

create or replace function dc_photo_paths(p_night bigint, p_user uuid, p_code text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare n dc_nights; staff boolean := false;
begin
  if nullif(trim(coalesce(p_code, '')), '') is not null then
    select * into n from dc_nights where room_code = upper(trim(p_code)) and status not in ('finished', 'cancelled')
     order by starts_at desc limit 1;
    if not found then return jsonb_build_object('ok', false, 'reason', 'bad_code'); end if;
  else
    select * into n from dc_nights where id = p_night;
    if not found or p_user is null then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
    staff := exists (select 1 from admins where user_id = p_user);
    if not staff and not exists (select 1 from dc_players where night_id = n.id and user_id = p_user and left_at is null) then
      return jsonb_build_object('ok', false, 'reason', 'not_joined');
    end if;
  end if;
  if n.photos_purged_at is not null then return jsonb_build_object('ok', true, 'night_id', n.id, 'items', '[]'::jsonb); end if;
  return jsonb_build_object('ok', true, 'night_id', n.id, 'items',
    (select coalesce(jsonb_agg(jsonb_build_object('key', photo_key, 'path', photo_path)), '[]')
       from dc_players where night_id = n.id and photo_path is not null and (staff or not photo_hidden)));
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
                                                 from dc_prompts pr where pr.active) end);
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
      'badge_earned', me.place <= 3);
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
                                     'title', case when n.winner_user_id is not null then 'Best Liar at ' || v.name end);
  end if;
  return res;
end $$;

create or replace function dc_admin_night(p_night bigint) returns jsonb
language sql volatile security definer set search_path = public as $$
  select case when dc_can_manage(n.venue_id) then jsonb_build_object(
    'night', to_jsonb(n) - 'settings', 'venue', (select name from venues where id = n.venue_id),
    'tv_url', 'https://crackem-support.pages.dev/dc/?code=' || n.room_code,
    'players', (select coalesce(jsonb_agg(jsonb_build_object('name', dc_label(n.id, p.user_id), 'score', p.score,
                  'fooled', p.fooled_total, 'joined_at', p.joined_at, 'method', p.join_method, 'staff', p.is_admin,
                  'eligible', p.eligible, 'place', p.place, 'opted_in', p.prompt_id is not null,
                  'photo', case when p.photo_path is not null then p.photo_key end, 'photo_hidden', p.photo_hidden, 'left', p.left_at is not null,
                  'checked_in', checked_in_today(p.user_id, n.venue_id, n.starts_at) or checked_in_today(p.user_id, n.venue_id))
                  order by p.score desc, p.joined_at), '[]') from dc_players p where p.night_id = n.id),
    'question', (select jsonb_build_object('text', q.question_text, 'truth', q.truth_text, 'round', q.round_no, 'q', q.q_no)
                   from dc_night_questions q where q.id = n.current_nq_id),
    'fakes', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'text', f.display_text, 'kind', f.kind,
                'by', case when f.user_id is not null then dc_label(n.id, f.user_id) end, 'hidden', f.hidden,
                'merged', f.merged_into is not null) order by f.created_at), '[]')
                from dc_fakes f where f.nq_id = n.current_nq_id),
    'bill', (select to_jsonb(b) from dc_bills b where b.night_id = n.id)) end
  from dc_nights n where n.id = p_night;
$$;

revoke all on function dc_leave(bigint), dc_photo_orphans() from public, anon, authenticated;
grant execute on function dc_leave(bigint) to authenticated;
grant execute on function dc_photo_orphans() to service_role;
