-- Don't Crack join selfies (Aubrey, Dec 14). Optional front-camera photo taken when joining a night.
--
-- Where photos live: private Storage bucket dc-photos, path <night_id>/<user_id>.jpg. Never the
-- public logos bucket and never profiles. The phone resizes before upload (max 640 px, JPEG).
--
-- Serving: Postgres can't sign Storage URLs, so dc_state, dc_tv and dc_reveal return each person's
-- photo as an opaque key (dc_players.photo_key, new on every upload) or null. The app and TV page
-- trade the keys for short-lived signed URLs at the dc-photos Edge Function, which asks
-- dc_photo_paths() who may see what:
--   * signed-in players: only nights they joined (staff: any night they can run, hidden included);
--   * the TV page: by room code, while the night is open (anyone with the code can open the TV).
-- A hidden photo (photo_hidden) is never returned to players or the TV, and hiding broadcasts on the
-- night's channel so every screen drops it at once.
--
-- Deletion: pg_cron calls the dc-photo-cleanup Edge Function hourly. It removes each night's files
-- through the Storage API once the night has finished (1 hour after finish, or a cancelled night,
-- or any night that started 20+ hours ago), then marks the night purged. If a night's files are
-- still there 22 hours after it finished, Aubrey gets one email.

alter table dc_players add column if not exists photo_path text;
alter table dc_players add column if not exists photo_hidden boolean not null default false;
alter table dc_players add column if not exists photo_key text;
alter table dc_nights add column if not exists photos_purged_at timestamptz;
alter table dc_nights add column if not exists photos_alerted_at timestamptz;

-- Private bucket: JPEG only, 1 MB cap (a 640 px selfie is ~80 KB).
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('dc-photos', 'dc-photos', false, 1048576, array['image/jpeg'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

-- The caller may write this object: their own <night>/<uid>.jpg, for an open night they joined.
create or replace function dc_photo_object_ok(p_name text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare m text[];
begin
  m := regexp_match(coalesce(p_name, ''), '^([0-9]{1,18})/([0-9a-f-]{36})\.jpg$');
  if m is null or auth.uid() is null or m[2] <> auth.uid()::text then return false; end if;
  return exists (select 1 from dc_players p join dc_nights n on n.id = p.night_id
                  where p.night_id = m[1]::bigint and p.user_id = auth.uid()
                    and n.status in ('lobby', 'live', 'paused') and n.photos_purged_at is null);
end $$;

drop policy if exists "dc photo upload" on storage.objects;
create policy "dc photo upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'dc-photos' and public.dc_photo_object_ok(name));
drop policy if exists "dc photo replace" on storage.objects;
create policy "dc photo replace" on storage.objects for update to authenticated
  using (bucket_id = 'dc-photos' and public.dc_photo_object_ok(name))
  with check (bucket_id = 'dc-photos' and public.dc_photo_object_ok(name));
-- Upsert needs to see the existing file; players see only their own.
drop policy if exists "dc photo own" on storage.objects;
create policy "dc photo own" on storage.objects for select to authenticated
  using (bucket_id = 'dc-photos' and public.dc_photo_object_ok(name));

-- The key a screen may show for this player tonight, or null (no photo, or hidden).
create or replace function dc_photo(p_night bigint, p_user uuid) returns text
language sql stable security definer set search_path = public as $$
  select case when p.photo_path is not null and not p.photo_hidden then p.photo_key end
    from dc_players p where p.night_id = p_night and p.user_id = p_user;
$$;

-- After uploading, the app records the photo (p_on) or removes it (not p_on). Skipping is simply
-- never calling this: play never depends on a photo.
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
    update dc_players set photo_path = path, photo_key = encode(gen_random_bytes(9), 'hex')
     where night_id = p_night and user_id = uid;
  else
    update dc_players set photo_path = null, photo_key = null where night_id = p_night and user_id = uid;
  end if;
  perform dc_notify(p_night, 'photos', '{}'::jsonb);
  return jsonb_build_object('ok', true, 'photo', dc_photo(p_night, uid));
end $$;

-- Staff: hide (or show again) one player's photo, by the key on the staff screen.
create or replace function dc_hide_photo(p_night bigint, p_key text, p_hidden boolean default true) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare n dc_nights; c int;
begin
  select * into n from dc_nights where id = p_night;
  if not found or not dc_can_manage(n.venue_id) then raise exception 'not allowed'; end if;
  update dc_players set photo_hidden = coalesce(p_hidden, true) where night_id = p_night and photo_key = p_key;
  get diagnostics c = row_count;
  if c = 0 then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  perform dc_notify(p_night, 'photos', jsonb_build_object('hidden', p_key));
  return jsonb_build_object('ok', true);
end $$;

-- For the dc-photos Edge Function only (service role): which files this caller may see.
-- p_user: the signed-in caller (checked by the function), or null for the TV with p_code.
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
    if not staff and not exists (select 1 from dc_players where night_id = n.id and user_id = p_user) then
      return jsonb_build_object('ok', false, 'reason', 'not_joined');
    end if;
  end if;
  if n.photos_purged_at is not null then return jsonb_build_object('ok', true, 'night_id', n.id, 'items', '[]'::jsonb); end if;
  return jsonb_build_object('ok', true, 'night_id', n.id, 'items',
    (select coalesce(jsonb_agg(jsonb_build_object('key', photo_key, 'path', photo_path)), '[]')
       from dc_players where night_id = n.id and photo_path is not null and (staff or not photo_hidden)));
end $$;

-- For the cleanup function: nights whose files are due to go (and that still have files).
create or replace function dc_photo_nights_due() returns bigint[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(n.id order by n.id), '{}')
    from dc_nights n
   where n.photos_purged_at is null
     and (n.status = 'cancelled'
          or (n.status = 'finished' and coalesce(n.finished_at, n.starts_at) < now() - interval '1 hour')
          or n.starts_at < now() - interval '20 hours')
     and exists (select 1 from storage.objects o where o.bucket_id = 'dc-photos' and o.name like n.id || '/%');
$$;

-- Cleanup reports back once a night's files are gone.
create or replace function dc_photos_purged(p_night bigint) returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  if exists (select 1 from storage.objects o where o.bucket_id = 'dc-photos' and o.name like p_night || '/%') then
    raise exception 'files still there for night %', p_night;
  end if;
  update dc_players set photo_path = null, photo_key = null where night_id = p_night;
  update dc_nights set photos_purged_at = now() where id = p_night;
end $$;

-- Hourly (pg_cron): ask the cleanup function to run, and email Aubrey once about any night whose
-- files are still there 22 hours after it finished (the promise is 24).
create or replace function dc_photo_cleanup_tick() returns void
language plpgsql volatile security definer set search_path = public as $$
declare r record;
begin
  perform net.http_post(url := 'https://dxdeqsoixtrbxyyhefdg.supabase.co/functions/v1/dc-photo-cleanup',
                        headers := '{"Content-Type": "application/json"}'::jsonb, body := '{}'::jsonb,
                        timeout_milliseconds := 60000);
  for r in select n.id, v.name from dc_nights n join venues v on v.id = n.venue_id
            where n.photos_purged_at is null and n.photos_alerted_at is null
              and coalesce(n.finished_at, n.starts_at) < now() - interval '22 hours'
              and exists (select 1 from storage.objects o where o.bucket_id = 'dc-photos' and o.name like n.id || '/%') loop
    perform email_aubrey('Don''t Crack photos not deleted yet (night ' || r.id || ')',
      'The selfies from the Don''t Crack night at ' || r.name || ' (night ' || r.id || ') are still in storage 22 hours after it ended. '
      || 'The hourly cleanup should have removed them. Check the dc-photo-cleanup function logs in Supabase.');
    update dc_nights set photos_alerted_at = now() where id = r.id;
  end loop;
end $$;

create or replace function dc_reveal(p_nq bigint) returns jsonb
language sql stable security definer set search_path = public as $$
  with nq as (select * from dc_night_questions where id = p_nq),
  opts as (
    select f.* from dc_fakes f where f.nq_id = p_nq and not f.hidden and f.merged_into is null
       and (f.kind = 'truth' or exists (select 1 from dc_vote_sets s where s.nq_id = p_nq and f.id = any (s.options)))
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', o.id, 'text', o.display_text, 'kind', o.kind,
      'authors', (select coalesce(jsonb_agg(dc_label(nq.night_id, a.user_id) order by a.created_at), '[]')
                    from dc_fakes a where a.kind = 'player' and not a.hidden and coalesce(a.merged_into, a.id) = o.id),
      'author_photos', (select coalesce(jsonb_agg(dc_photo(nq.night_id, a.user_id) order by a.created_at), '[]')
                    from dc_fakes a where a.kind = 'player' and not a.hidden and coalesce(a.merged_into, a.id) = o.id),
      'fooled_photos', (select coalesce(jsonb_agg(dc_photo(nq.night_id, v.user_id) order by v.voted_at), '[]')
                   from dc_votes v where v.nq_id = p_nq and v.fake_id = o.id),
      'fooled', (select coalesce(jsonb_agg(dc_label(nq.night_id, v.user_id) order by v.voted_at), '[]')
                   from dc_votes v where v.nq_id = p_nq and v.fake_id = o.id))
    order by (o.kind = 'truth'), (select count(*) from dc_votes v where v.nq_id = p_nq and v.fake_id = o.id), o.created_at), '[]')
  from opts o, nq;
$$;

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
    'room_code', case when me.user_id is not null or dc_can_manage(n.venue_id) then n.room_code end,
    'players', (select count(*) from dc_players where night_id = p_night),
    'joined', me.user_id is not null,
    'staff', dc_can_manage(n.venue_id),
    'tv_url', 'https://crackem-support.pages.dev/dc/?code=' || n.room_code,
    -- Their check-in here, so the game screen can confirm it once the dwell time is up.
    'checkin', (select jsonb_build_object('id', c.id, 'status', c.status,
                  'ready_at', c.dwell_from + dwell_minutes() * interval '1 minute')
                  from checkins c where me.user_id is not null and c.user_id = uid and c.venue_id = n.venue_id
                   and ((c.status = 'pending' and c.created_at > now() - interval '3 hours')
                        or (c.status = 'confirmed' and c.confirmed_at > n.starts_at - interval '6 hours'))
                 order by (c.status = 'confirmed') desc, c.created_at desc limit 1),
    'me', case when me.user_id is not null then jsonb_build_object(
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
    'players', (select count(*) from dc_players where night_id = n.id));
  if n.status in ('scheduled', 'lobby') then
    res := res || jsonb_build_object('names', (select coalesce(jsonb_agg(dc_label(n.id, user_id) order by joined_at), '[]')
                                                 from dc_players where night_id = n.id),
                                     'people', (select coalesce(jsonb_agg(jsonb_build_object('name', dc_label(n.id, user_id),
                                                   'photo', dc_photo(n.id, user_id)) order by joined_at), '[]')
                                                 from dc_players where night_id = n.id));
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
                  'photo', case when p.photo_path is not null then p.photo_key end, 'photo_hidden', p.photo_hidden,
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

-- Grants --------------------------------------------------------------------------------------
revoke all on function dc_photo_object_ok(text), dc_photo(bigint, uuid), dc_set_photo(bigint, boolean),
  dc_hide_photo(bigint, text, boolean), dc_photo_paths(bigint, uuid, text), dc_photo_nights_due(),
  dc_photos_purged(bigint), dc_photo_cleanup_tick() from public, anon, authenticated;
grant execute on function dc_photo_object_ok(text), dc_set_photo(bigint, boolean), dc_hide_photo(bigint, text, boolean)
  to authenticated;
grant execute on function dc_photo_paths(bigint, uuid, text), dc_photo_nights_due(), dc_photos_purged(bigint)
  to service_role;
-- The patched functions keep their earlier grants (create or replace keeps them).

-- Hourly cleanup at :23.
create extension if not exists pg_cron;
select cron.unschedule('dc-photo-cleanup') where exists (select 1 from cron.job where jobname = 'dc-photo-cleanup');
select cron.schedule('dc-photo-cleanup', '23 * * * *', 'select public.dc_photo_cleanup_tick()');
