-- Don't Crack is on site only (Aubrey, Dec 14): "remove option to join when not at the brewery's
-- location. must be on site to play." dc_join now needs the phone within the brewery's 150 m
-- geofence for joining and rejoining. The room code no longer admits anyone (it still opens the TV
-- page). p_room_code stays in the signature so older app builds keep working; it is ignored.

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
  -- On site only (Aubrey, Dec 14): the phone must be at the brewery, for joining and rejoining.
  -- The room code no longer lets anyone in; a phone reporting a faked location is refused.
  here := coalesce(trivia_here(n.venue_id, p_lat, p_lon), false) and not coalesce(p_mocked, false);
  -- Left earlier: back in while the night is still running, score kept, playing from the next question.
  if exists (select 1 from dc_players where night_id = p_night and user_id = uid and left_at is not null) then
    if n.status not in ('lobby', 'live', 'paused') then return jsonb_build_object('ok', false, 'reason', 'over'); end if;
    if not here then return jsonb_build_object('ok', false, 'reason', case when coalesce(p_mocked, false) then 'mocked' else 'too_far' end); end if;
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
  if not here then return jsonb_build_object('ok', false, 'reason', case when coalesce(p_mocked, false) then 'mocked' else 'too_far' end); end if;
  method := 'geofence';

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
