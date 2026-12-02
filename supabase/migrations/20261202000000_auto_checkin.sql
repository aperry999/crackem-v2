-- Automatic check-ins (Aubrey, 2026-12-02: "Yes, at 15 min while there").
--
-- With arrival detection on, the phone checks the person in by itself once they've been at
-- the brewery 15 minutes, from a fresh location reading, and tells them with a notification.
-- If the phone couldn't do that in time (Android can delay background work), leaving after
-- 15+ minutes checks them in instead. Tapping Check in still works as before.

alter table checkins
  add column method text not null default 'tap' check (method in ('tap', 'auto', 'departure'));

-- The phone's 15-minute check. Never starts a timer: if the person hasn't been here 15
-- minutes by the server's arrival record, it answers not_yet and the phone asks again later.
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
  if exists (select 1 from checkins where user_id = uid and venue_id = p_venue and status = 'confirmed'
             and confirmed_at > now() - interval '4 hours') then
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

-- Leaving now also checks the person in if they stayed 15+ minutes and nothing else did.
drop function if exists record_departure(text, timestamptz);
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
  if exists (select 1 from checkins where user_id = uid and venue_id = p_venue and status = 'confirmed'
             and confirmed_at > a.arrived_at - interval '4 hours') then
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
