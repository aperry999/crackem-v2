-- One check-in per brewery per day (Aubrey, Dec 3: "Users should only be able to check in once
-- per day"). Was: once per 4 hours, so an afternoon and an evening visit both counted.
-- "Day" is the brewery's local calendar day (its market's time zone; test breweries use Eastern).
-- Redeeming an incentive still works on a second visit; it just doesn't add a second check-in.

create or replace function checked_in_today(p_user uuid, p_venue text, p_at timestamptz default now())
returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from checkins c, venues v join markets m on m.id = v.market_id
     where v.id = p_venue and c.user_id = p_user and c.venue_id = p_venue and c.status = 'confirmed'
       and (c.confirmed_at at time zone coalesce(nullif(m.tz, 'UTC'), 'America/New_York'))::date
         = (p_at at time zone coalesce(nullif(m.tz, 'UTC'), 'America/New_York'))::date);
$$;
revoke execute on function checked_in_today(uuid, text, timestamptz) from public, anon, authenticated;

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

create or replace function redeem_incentive(p_incentive bigint, p_lat float8, p_lon float8,
                                            p_mocked boolean default false, p_commit boolean default false)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  i venue_incentives;
  v venues;
  avail timestamptz;
  rid bigint;
  here geography := st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography;
  pend checkins;
  cid bigint;
  checkin jsonb;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if not flag_on('brewery_incentives') then return jsonb_build_object('ok', false, 'reason', 'off'); end if;
  select * into i from venue_incentives where id = p_incentive and active;
  if not found or not incentive_state_ok(i.venue_id) then return jsonb_build_object('ok', false, 'reason', 'gone'); end if;
  if not is_plus(uid) then return jsonb_build_object('ok', false, 'reason', 'not_plus'); end if;
  select * into v from venues where id = i.venue_id;
  if p_mocked then return jsonb_build_object('ok', false, 'reason', 'mock_location'); end if;
  if v.location is null or p_lat is null or st_distance(v.location, here) > 150 then
    return jsonb_build_object('ok', false, 'reason', 'too_far');
  end if;
  -- One at a time per person and incentive, so a double tap can't redeem twice.
  perform pg_advisory_xact_lock(hashtextextended(uid::text || ':' || p_incentive, 0));
  avail := incentive_available_at(p_incentive, uid);
  if avail is not null then
    return jsonb_build_object('ok', false, 'reason', 'not_yet', 'available_at', avail);
  end if;
  if not p_commit then return jsonb_build_object('ok', true, 'committed', false); end if;
  insert into incentive_redemptions (incentive_id, user_id, redeem_days) values (p_incentive, uid, i.redeem_days)
  returning id into rid;

  -- Redeeming checks you in on the spot (no 15-minute wait), unless you already are.
  if not checked_in_today(uid, i.venue_id) then
    select * into pend from checkins where user_id = uid and venue_id = i.venue_id and status = 'pending'
       and created_at > now() - interval '3 hours' order by created_at desc limit 1;
    if found then
      cid := pend.id;
      update checkins set status = 'confirmed', confirmed_at = now(), method = 'incentive', location = here where id = cid;
    else
      insert into checkins (user_id, venue_id, location, status, dwell_from, confirmed_at, method)
      values (uid, i.venue_id, here, 'confirmed', now(), now(), 'incentive')
      returning id into cid;
    end if;
    checkin := finish_check_in(cid) || jsonb_build_object('pending_checkin', pend.id);
  end if;

  return jsonb_build_object('ok', true, 'committed', true, 'redemption_id', rid, 'redeemed_at', now(),
                            'available_at', now() + make_interval(days => i.redeem_days), 'checkin', checkin);
end;
$$;
