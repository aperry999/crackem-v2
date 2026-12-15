-- Brewery promo images on the Liebation TV during the lobby and breaks (Aubrey, Dec 15).
-- Public bucket dc-promos (the brewery's own public ads), path <venue_id>/<uuid>.<ext>, jpg/png/webp up to 5 MB.
-- The app resizes to 1920 px on the long side before upload. dc_nights.promo_ids: null = every active promo
-- for the brewery that night; an array = only those (empty = none). Rematches use their first night's pick.

insert into app_config (key, value) values ('dc_promo_every_secs', '120'), ('dc_promo_show_secs', '15'),
  ('dc_promo_max_images', '5') on conflict (key) do nothing;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('dc-promos', 'dc-promos', true, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update set public = true, file_size_limit = 5242880,
  allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp'];

-- Staff of the brewery in the first path segment (today: admins). The storage policies call it as the user.
grant execute on function dc_can_manage(text) to authenticated;
drop policy if exists "dc promo upload" on storage.objects;
create policy "dc promo upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'dc-promos' and public.dc_can_manage(split_part(name, '/', 1)));
drop policy if exists "dc promo delete" on storage.objects;
create policy "dc promo delete" on storage.objects for delete to authenticated
  using (bucket_id = 'dc-promos' and public.dc_can_manage(split_part(name, '/', 1)));
drop policy if exists "dc promo staff read" on storage.objects;
create policy "dc promo staff read" on storage.objects for select to authenticated
  using (bucket_id = 'dc-promos' and public.dc_can_manage(split_part(name, '/', 1)));

create table if not exists dc_promos (
  id          bigint generated always as identity primary key,
  venue_id    text not null references venues(id) on delete cascade,
  path        text not null unique,
  width       int,
  height      int,
  starts_on   date,
  ends_on     date,
  sort_order  int not null default 0,
  active      boolean not null default true,
  created_by  uuid default auth.uid(),
  created_at  timestamptz not null default now(),
  check (ends_on is null or starts_on is null or ends_on >= starts_on)
);
create index if not exists dc_promos_venue on dc_promos (venue_id, sort_order);
alter table dc_promos enable row level security;   -- reached only through the functions below

alter table dc_nights add column if not exists promo_ids bigint[];

-- Library for one brewery, in show order.
create or replace function dc_promos_list(p_venue text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not dc_can_manage(p_venue) then raise exception 'not allowed'; end if;
  return jsonb_build_object('max', dc_cfg('dc_promo_max_images', p_venue), 'today', venue_local_date(p_venue, now()),
    'promos', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'path', path, 'width', width, 'height', height,
                 'starts_on', starts_on, 'ends_on', ends_on, 'sort_order', sort_order, 'active', active) order by sort_order, id), '[]')
                 from dc_promos where venue_id = p_venue));
end $$;

-- After the upload: record it. Over the active limit, it's saved switched off.
create or replace function dc_promo_add(p_venue text, p_path text, p_width int, p_height int) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  on_n int;
  pid bigint;
  act boolean;
begin
  if not dc_can_manage(p_venue) then raise exception 'not allowed'; end if;
  if split_part(p_path, '/', 1) <> p_venue then raise exception 'bad path'; end if;
  if not exists (select 1 from storage.objects where bucket_id = 'dc-promos' and name = p_path) then
    return jsonb_build_object('ok', false, 'reason', 'no_upload');
  end if;
  select count(*) into on_n from dc_promos where venue_id = p_venue and active;
  act := on_n < dc_cfg('dc_promo_max_images', p_venue);
  insert into dc_promos (venue_id, path, width, height, sort_order, active)
  values (p_venue, p_path, p_width, p_height,
          coalesce((select max(sort_order) + 1 from dc_promos where venue_id = p_venue), 0), act)
  returning id into pid;
  return jsonb_build_object('ok', true, 'id', pid, 'active', act);
end $$;

-- Dates and on/off. Turning one on past the limit is refused.
create or replace function dc_promo_update(p_id bigint, p_active boolean, p_starts date, p_ends date) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  p dc_promos;
begin
  select * into p from dc_promos where id = p_id;
  if not found or not dc_can_manage(p.venue_id) then raise exception 'not allowed'; end if;
  if p_ends is not null and p_starts is not null and p_ends < p_starts then
    return jsonb_build_object('ok', false, 'reason', 'dates');
  end if;
  if p_active and not p.active and (select count(*) from dc_promos where venue_id = p.venue_id and active)
                                    >= dc_cfg('dc_promo_max_images', p.venue_id) then
    return jsonb_build_object('ok', false, 'reason', 'max');
  end if;
  update dc_promos set active = p_active, starts_on = p_starts, ends_on = p_ends where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function dc_promo_reorder(p_venue text, p_ids bigint[]) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
begin
  if not dc_can_manage(p_venue) then raise exception 'not allowed'; end if;
  update dc_promos p set sort_order = x.ord from unnest(p_ids) with ordinality x(id, ord)
   where p.id = x.id and p.venue_id = p_venue;
  return jsonb_build_object('ok', true);
end $$;

-- Deletes the row and returns the file path; the app then removes the file from Storage
-- (Postgres can't delete Storage files itself).
create or replace function dc_promo_delete(p_id bigint) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  p dc_promos;
begin
  select * into p from dc_promos where id = p_id;
  if not found or not dc_can_manage(p.venue_id) then raise exception 'not allowed'; end if;
  delete from dc_promos where id = p_id;
  update dc_nights set promo_ids = array_remove(promo_ids, p_id) where promo_ids @> array[p_id];
  return jsonb_build_object('ok', true, 'path', p.path);
end $$;

-- Active promos for the schedule form (several breweries at once).
create or replace function dc_promos_for(p_venues text[]) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'venue_id', p.venue_id, 'path', p.path,
           'starts_on', p.starts_on, 'ends_on', p.ends_on) order by p.venue_id, p.sort_order, p.id), '[]')
    from dc_promos p where p.venue_id = any(p_venues) and p.active and dc_can_manage(p.venue_id);
$$;

-- Public file address; the bucket is public.
create or replace function dc_promo_base() returns text
language sql immutable as $$
  select 'https://dxdeqsoixtrbxyyhefdg.supabase.co/storage/v1/object/public/dc-promos/';
$$;

-- What the TV cycles tonight: active, in date (brewery's local date), in the night's pick, show order, at most the limit.
create or replace function dc_promo_urls(n dc_nights) returns jsonb
language sql stable security definer set search_path = public as $$
  with pick as (select coalesce(n.promo_ids, (select r.promo_ids from dc_nights r where r.id = n.root_night_id)) ids),
       d as (select venue_local_date(n.venue_id, now()) today)
  select coalesce(jsonb_agg(jsonb_build_object('url', dc_promo_base() || x.path, 'w', x.width, 'h', x.height) order by x.sort_order, x.id), '[]')
    from (select p.* from dc_promos p, pick, d
           where p.venue_id = n.venue_id and p.active
             and (p.starts_on is null or p.starts_on <= d.today) and (p.ends_on is null or p.ends_on >= d.today)
             and (pick.ids is null or p.id = any(pick.ids))
           order by p.sort_order, p.id
           limit dc_set(n, 'dc_promo_max_images')::int) x;
$$;


-- The promo block screens get with the night. Images come in the lobby (so the TV can preload them)
-- and breaks; cycle_from is when this phase began. Screens show image k (k = 1, 2, ...) from
-- cycle_from + k * every_secs for show_secs, cycling, timed on the server clock. Settings come from
-- the night's snapshot once it is live, so changing them mid-night changes nothing.
create or replace function dc_promo_info(n dc_nights) returns jsonb
language sql stable security definer set search_path = public as $$
  select case
    when n.status in ('scheduled', 'lobby') then jsonb_build_object(
      'images', dc_promo_urls(n), 'every_secs', dc_set(n, 'dc_promo_every_secs'), 'show_secs', dc_set(n, 'dc_promo_show_secs'),
      -- Before the lobby opens the TV may already be on: cycle from when the night was scheduled.
      'cycle_from', case when n.status = 'scheduled' then n.created_at
                         else greatest(n.created_at, n.starts_at - dc_set(n, 'dc_lobby_open_mins') * interval '1 minute') end)
    when n.status = 'live' and n.phase = 'break' then jsonb_build_object(
      'images', dc_promo_urls(n), 'every_secs', dc_set(n, 'dc_promo_every_secs'), 'show_secs', dc_set(n, 'dc_promo_show_secs'),
      'cycle_from', n.phase_ends_at - dc_set(n, 'dc_break_secs') * interval '1 second')
    else jsonb_build_object('images', '[]'::jsonb) end;
$$;

drop function if exists dc_schedule_night(text[], timestamp, text, text, boolean, boolean);

create or replace function dc_snapshot(p_venue text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_object_agg(k, dc_cfg(k, p_venue))
    from unnest(array['dc_write_secs','dc_vote_secs','dc_reveal_secs','dc_break_secs','dc_grace_secs',
      'dc_submit_grace_secs','dc_mult_r1','dc_mult_r2','dc_mult_r3','dc_pts_truth','dc_pts_fooled',
      'dc_show_all_max','dc_vote_set_size','dc_min_options','dc_min_players','dc_cancel_after_mins',
      'dc_lobby_open_mins','dc_r3_min_optins','dc_rate_cents','dc_free_under','dc_cap_cents',
      'dc_rematch_on','dc_rematch_window_secs','dc_rematch_decide_secs','dc_rematch_min_yes','dc_rematch_rounds',
      'dc_rematch_max','dc_after_dark_rematch',
      'dc_promo_every_secs','dc_promo_show_secs','dc_promo_max_images']) k;
$$;

create or replace function dc_schedule_night(p_venues text[], p_local_start timestamp, p_mode text,
                                             p_promo text, p_no_charge boolean, p_rematch boolean default null,
                                             p_promo_ids bigint[] default null) returns jsonb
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
                           status, phase, phase_ends_at, created_by, rematch_allowed, promo_ids)
    values (vid, v.market_id, st, venue_local_date(vid, st), coalesce(p_mode, 'family'), nullif(trim(coalesce(p_promo, '')), ''),
            dc_new_room_code(), coalesce(p_no_charge, false), 'scheduled', 'lobby',
            st - ((dc_cfg('dc_lobby_open_mins', vid)) * interval '1 minute'), auth.uid(),
            coalesce(p_rematch, dc_cfg('dc_rematch_on', vid) = 1),
            case when p_promo_ids is not null then
              coalesce((select array_agg(x) from unnest(p_promo_ids) x where exists (select 1 from dc_promos p where p.id = x and p.venue_id = vid)), '{}') end)
    returning id into nid;
    if v.test_owner is null then
      insert into events (id, venue_id, market_id, title, category, event_date, starts_at, ends_at, source)
      values ('dc-' || nid, vid, v.market_id, 'Liebation game night', 'games', venue_local_date(vid, st), st,
              st + interval '1 hour', 'crackem')
      on conflict (id) do nothing;
      update dc_nights set event_id = 'dc-' || nid where id = nid;
    end if;
    ids := ids || nid;
  end loop;
  return jsonb_build_object('ok', true, 'ids', to_jsonb(ids));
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
  if n.phase in ('break', 'final') then res := res || jsonb_build_object('leaderboard', dc_leaderboard(n.id, 10)); end if;
  if n.status = 'finished' then
    res := res || jsonb_build_object('top', (select coalesce(jsonb_agg(jsonb_build_object('place', place, 'name', dc_label(n.id, user_id), 'score', score) order by place), '[]')
                                               from dc_players where night_id = n.id and place <= 3),
                                     'title', case when n.winner_user_id is not null then 'Best Liar at ' || v.name end,
                                     'rematch', dc_rematch_info(n, null));
  end if;
  return res;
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

revoke all on function dc_promos_list(text), dc_promo_add(text, text, int, int), dc_promo_update(bigint, boolean, date, date),
  dc_promo_reorder(text, bigint[]), dc_promo_delete(bigint), dc_promos_for(text[]), dc_promo_urls(dc_nights), dc_promo_info(dc_nights) from public, anon;
grant execute on function dc_promos_list(text), dc_promo_add(text, text, int, int), dc_promo_update(bigint, boolean, date, date),
  dc_promo_reorder(text, bigint[]), dc_promo_delete(bigint), dc_promos_for(text[]) to authenticated;
revoke all on function dc_schedule_night(text[], timestamp, text, text, boolean, boolean, bigint[]) from public, anon, authenticated;
grant execute on function dc_schedule_night(text[], timestamp, text, text, boolean, boolean, bigint[]) to authenticated;
