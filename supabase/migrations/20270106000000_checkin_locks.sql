-- Stop double check-ins (Aubrey, Dec 13). On Android a batch of queued location readings can
-- wake the app several times in the same second, and each call to auto_check_in /
-- record_departure saw "not checked in today" before any of the others had saved. Result: 3-4
-- confirmed check-ins for one visit (Rockpit Dec 11, Toll Road Dec 12) and two open arrivals for
-- one tap (Rockpit Dec 13). Each function that reads-then-writes a visit now waits its turn for
-- that person and brewery, so the second call sees the first one's row.

create or replace function lock_visit(p_user uuid, p_venue text)
returns void
language sql volatile security definer set search_path = public as $$
  select pg_advisory_xact_lock(hashtextextended(p_user::text || '/' || p_venue, 0));
$$;
revoke execute on function lock_visit(uuid, text) from public, anon, authenticated;

create or replace function record_arrival(p_venue text, p_lat double precision, p_lon double precision,
                                          p_at timestamptz default now(), p_mocked boolean default false)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  v venues;
  at timestamptz := least(coalesce(p_at, now()), now());
begin
  if uid is null then raise exception 'not signed in'; end if;
  perform lock_visit(uid, p_venue);  -- one call at a time per person and brewery
  if p_mocked then return jsonb_build_object('ok', false, 'reason', 'mock_location'); end if;
  if at < now() - interval '1 hour' then return jsonb_build_object('ok', false, 'reason', 'stale'); end if;
  select * into v from venues where id = p_venue and status = 'active';
  if not found or v.location is null then raise exception 'unknown venue'; end if;
  if st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) > 250 then
    return jsonb_build_object('ok', false, 'reason', 'too_far');
  end if;
  -- Already inside (open arrival, or left under 10 minutes ago: GPS drift at the door)?
  update arrivals set left_at = null
   where id = (select id from arrivals where user_id = uid and venue_id = p_venue
                 and arrived_at > now() - interval '6 hours'
                 and (left_at is null or left_at > at - interval '10 minutes')
               order by arrived_at limit 1);
  if not found then
    insert into arrivals (user_id, venue_id, arrived_at) values (uid, p_venue, at);
  end if;
  return jsonb_build_object('ok', true);
end;
$$;

create or replace function check_in(p_venue text, p_lat double precision, p_lon double precision,
                                    p_mocked boolean default false)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  v venues;
  here geography := st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography;
  pend checkins;
  arrived timestamptz;
  cid bigint;
  ready timestamptz;
begin
  if uid is null then raise exception 'not signed in'; end if;
  perform lock_visit(uid, p_venue);  -- one call at a time per person and brewery
  if p_mocked then return jsonb_build_object('ok', false, 'reason', 'mock_location'); end if;
  select * into v from venues where id = p_venue and status = 'active';
  if not found then raise exception 'unknown venue'; end if;
  if v.location is null or st_distance(v.location, here) > 150 then
    return jsonb_build_object('ok', false, 'reason', 'too_far');
  end if;
  if checked_in_today(uid, p_venue) then
    return jsonb_build_object('ok', false, 'reason', 'already_checked_in');
  end if;

  -- Time already spent here, from arrival detection.
  select min(arrived_at) into arrived from arrivals
   where user_id = uid and venue_id = p_venue and arrived_at > now() - interval '6 hours'
     and (left_at is null or left_at > now() - interval '10 minutes');

  -- Tapped again while a timer runs: same pending check-in (credit an earlier arrival).
  select * into pend from checkins where user_id = uid and venue_id = p_venue and status = 'pending'
     and created_at > now() - interval '3 hours' order by created_at desc limit 1;
  if found then
    cid := pend.id;
    update checkins set dwell_from = least(pend.dwell_from, coalesce(arrived, pend.dwell_from)), location = here
     where id = cid returning dwell_from + make_interval(mins => dwell_minutes()) into ready;
  else
    insert into checkins (user_id, venue_id, location, status, dwell_from)
    values (uid, p_venue, here, 'pending', coalesce(arrived, now()))
    returning id, dwell_from + make_interval(mins => dwell_minutes()) into cid, ready;
  end if;

  if ready <= now() then
    update checkins set status = 'confirmed', confirmed_at = now() where id = cid;
    return finish_check_in(cid);
  end if;
  return jsonb_build_object('ok', true, 'pending', true, 'checkin_id', cid, 'ready_at', ready,
                            'credited_minutes', floor(extract(epoch from now() - coalesce(arrived, now())) / 60));
end;
$$;

create or replace function confirm_check_in(p_checkin bigint, p_lat double precision, p_lon double precision,
                                            p_mocked boolean default false)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  c checkins;
  v venues;
  ready timestamptz;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select * into c from checkins where id = p_checkin and user_id = auth.uid();
  if not found then raise exception 'unknown check-in'; end if;
  -- Wait for any other call for this person and brewery, then read the row again.
  perform lock_visit(c.user_id, c.venue_id);
  select * into c from checkins where id = p_checkin;
  if c.status = 'confirmed' then return finish_check_in(c.id); end if;
  if c.created_at < now() - interval '3 hours' then
    return jsonb_build_object('ok', false, 'reason', 'expired');
  end if;
  if p_mocked then return jsonb_build_object('ok', false, 'reason', 'mock_location'); end if;
  select * into v from venues where id = c.venue_id;
  if st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) > 150 then
    return jsonb_build_object('ok', false, 'reason', 'too_far');
  end if;
  ready := c.dwell_from + make_interval(mins => dwell_minutes());
  if ready > now() then
    return jsonb_build_object('ok', false, 'reason', 'not_yet', 'ready_at', ready);
  end if;
  if checked_in_today(c.user_id, c.venue_id) then
    return jsonb_build_object('ok', false, 'reason', 'already_checked_in');
  end if;
  update checkins set status = 'confirmed', confirmed_at = now() where id = c.id;
  return finish_check_in(c.id);
end;
$$;

create or replace function auto_check_in(p_venue text, p_lat double precision, p_lon double precision,
                                         p_mocked boolean default false)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  v venues;
  here geography := st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography;
  arrived timestamptz;
  pend checkins;
  cid bigint;
begin
  if uid is null then raise exception 'not signed in'; end if;
  perform lock_visit(uid, p_venue);  -- one call at a time per person and brewery
  if p_mocked then return jsonb_build_object('ok', false, 'reason', 'mock_location'); end if;
  select * into v from venues where id = p_venue and status = 'active';
  if not found then raise exception 'unknown venue'; end if;
  if v.location is null or st_distance(v.location, here) > 150 then
    return jsonb_build_object('ok', false, 'reason', 'too_far');
  end if;
  if checked_in_today(uid, p_venue) then
    return jsonb_build_object('ok', false, 'reason', 'already_checked_in');
  end if;

  select min(arrived_at) into arrived from arrivals
   where user_id = uid and venue_id = p_venue and arrived_at > now() - interval '6 hours'
     and (left_at is null or left_at > now() - interval '10 minutes');
  if arrived is null then return jsonb_build_object('ok', false, 'reason', 'no_arrival'); end if;
  if arrived + make_interval(mins => dwell_minutes()) > now() then
    return jsonb_build_object('ok', false, 'reason', 'not_yet',
                              'ready_at', arrived + make_interval(mins => dwell_minutes()));
  end if;

  -- They tapped Check in earlier and a timer is running: that check-in is the one that counts.
  select * into pend from checkins where user_id = uid and venue_id = p_venue and status = 'pending'
     and created_at > now() - interval '3 hours' order by created_at desc limit 1;
  if found then
    cid := pend.id;
    update checkins set status = 'confirmed', confirmed_at = now(), method = 'auto', location = here,
                        dwell_from = least(pend.dwell_from, arrived)
     where id = cid;
  else
    insert into checkins (user_id, venue_id, location, status, dwell_from, confirmed_at, method)
    values (uid, p_venue, here, 'confirmed', arrived, now(), 'auto')
    returning id into cid;
  end if;
  return finish_check_in(cid) || jsonb_build_object('venue_name', v.name);
end;
$$;

create or replace function record_departure(p_venue text, p_at timestamptz default now())
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  at timestamptz := least(coalesce(p_at, now()), now());
  a arrivals;
  v venues;
  pend checkins;
  cid bigint;
begin
  if uid is null then raise exception 'not signed in'; end if;
  perform lock_visit(uid, p_venue);  -- one call at a time per person and brewery
  update arrivals set left_at = at
   where user_id = uid and venue_id = p_venue and left_at is null;
  if not found then return jsonb_build_object('ok', true, 'checked_in', false); end if;
  select * into a from arrivals where user_id = uid and venue_id = p_venue and left_at = at
   order by arrived_at limit 1;
  if at - a.arrived_at < make_interval(mins => dwell_minutes()) then
    return jsonb_build_object('ok', true, 'checked_in', false);
  end if;
  if checked_in_today(uid, p_venue, a.arrived_at) then
    return jsonb_build_object('ok', true, 'checked_in', false);
  end if;
  select * into v from venues where id = p_venue;

  select * into pend from checkins where user_id = uid and venue_id = p_venue and status = 'pending'
     and created_at > now() - interval '3 hours' order by created_at desc limit 1;
  if found then
    cid := pend.id;
    update checkins set status = 'confirmed', confirmed_at = at, method = 'departure',
                        dwell_from = least(pend.dwell_from, a.arrived_at)
     where id = cid;
  else
    insert into checkins (user_id, venue_id, location, status, dwell_from, confirmed_at, method)
    values (uid, p_venue, v.location, 'confirmed', a.arrived_at, at, 'departure')
    returning id into cid;
  end if;
  return finish_check_in(cid) || jsonb_build_object('checked_in', true, 'venue_name', v.name);
end;
$$;

-- Clean up the duplicates already made: same person, brewery and local day, confirmed within
-- two minutes of the first one. Nothing references them (no rewards, reports or Crack It plays).
delete from checkins d
 using checkins k, venues v join markets m on m.id = v.market_id
 where d.status = 'confirmed' and k.status = 'confirmed'
   and d.user_id = k.user_id and d.venue_id = k.venue_id and d.id > k.id
   and v.id = d.venue_id
   and abs(extract(epoch from d.confirmed_at - k.confirmed_at)) < 120
   and (d.confirmed_at at time zone coalesce(nullif(m.tz, 'UTC'), 'America/New_York'))::date
     = (k.confirmed_at at time zone coalesce(nullif(m.tz, 'UTC'), 'America/New_York'))::date
   and not exists (select 1 from reward_grants r where r.checkin_id = d.id)
   and not exists (select 1 from attribute_reports r where r.checkin_id = d.id)
   and not exists (select 1 from crackit_plays r where r.checkin_id = d.id);

-- Duplicate open arrivals (same person and brewery, started within a second): keep the first.
delete from arrivals d
 using arrivals k
 where d.user_id = k.user_id and d.venue_id = k.venue_id and d.id > k.id
   and d.left_at is null and k.left_at is null
   and abs(extract(epoch from d.arrived_at - k.arrived_at)) < 1;
