-- Rename the game to Liebation everywhere a person sees it (Aubrey, Dec 15).
-- Only user-facing text changes: dc_ tables, functions, settings keys and the dc-photos bucket keep their names.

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
      values ('dc-' || nid, vid, v.market_id, 'Liebation game night', 'games', venue_local_date(vid, st), st,
              st + interval '1 hour', 'crackem')
      on conflict (id) do nothing;
      update dc_nights set event_id = 'dc-' || nid where id = nid;
    end if;
    ids := ids || nid;
  end loop;
  return jsonb_build_object('ok', true, 'ids', to_jsonb(ids));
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
    perform email_aubrey('Approve an After dark Liebation rematch at ' || v.name,
      'Every player who voted for the rematch at ' || v.name || ' (night ' || rid || ') asked for After dark. '
      || 'It starts at ' || to_char(start_at at time zone venue_tz(v.id), 'HH12:MI AM') || ' local time and stays Family unless '
      || 'you approve it before then: Crackem app > You > Liebation staff > the rematch > Approve After dark.');
  end if;
  perform dc_notify(p_night, 'rematch', jsonb_build_object('state', 'created', 'night_id', rid));
  return 'rematch_created';
end $$;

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
    perform email_aubrey('Liebation photos not deleted yet (night ' || r.id || ')',
      'The selfies from the Liebation night at ' || r.name || ' (night ' || r.id || ') are still in storage 22 hours after it ended. '
      || 'The hourly cleanup should have removed them. Check the dc-photo-cleanup function logs in Supabase.');
    update dc_nights set photos_alerted_at = now() where id = r.id;
  end loop;
end $$;

create or replace function dc_admin_set_setting(p_key text, p_value text) returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if p_key !~ '^dc_[a-z0-9_]+(:(venue|market):[A-Za-z0-9_.-]+)?$' then raise exception 'not a Liebation setting'; end if;
  if p_value !~ '^[0-9]+(\.[0-9]+)?$' then raise exception 'must be a number'; end if;
  insert into app_config (key, value) values (p_key, p_value) on conflict (key) do update set value = excluded.value;
end $$;

update flags set note = 'Liebation badge on the badges page' where key = 'dont_crack';
update badges set blurb = 'Finish in the top 3 at a Liebation game night.' where key = 'straightface';
-- Future nights' calendar entries; past nights keep their old title.
update events set title = 'Liebation game night'
 where id like 'dc-%' and source = 'crackem' and title = 'Don''t Crack game night' and starts_at > now();
