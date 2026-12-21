-- Automatic check-ins go to the venue nearest the phone (Aubrey, Dec 21).
-- In Málaga the phone sat in The Kiwi (83 m from Central Beers) and Central's geofence finished
-- its 15 minutes first, so the check-in went to Central. Now: if another active venue is closer to
-- where the phone is and the person has an open arrival there, the check-in goes there; with no
-- arrival there it is refused (closer_venue). The once-a-day check runs against that venue.
-- Two auto check-ins at neighbouring bars on one night are allowed (Aubrey's call).
-- Applied to the live database on Dec 21 before this file was committed.

create or replace function public.auto_check_in(p_venue text, p_lat double precision, p_lon double precision, p_mocked boolean default false)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  uid uuid := auth.uid();
  v venues;
  here geography := st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography;
  target text := p_venue;
  nearest text;
  arrived timestamptz;
  pend checkins;
  cid bigint;
begin
  if uid is null then raise exception 'not signed in'; end if;
  perform lock_visit(uid, p_venue);
  if p_mocked then return jsonb_build_object('ok', false, 'reason', 'mock_location'); end if;
  select * into v from venues where id = p_venue and status = 'active';
  if not found then raise exception 'unknown venue'; end if;
  if v.location is null or st_distance(v.location, here) > 150 then
    return jsonb_build_object('ok', false, 'reason', 'too_far');
  end if;

  -- 1. Which active venue is the phone actually closest to?
  select x.id into nearest from venues x
   where x.status = 'active' and x.location is not null
     and (x.test_owner is null or sees_test_venue(x.test_owner))
     and st_dwithin(x.location, here, 150)
   order by x.location <-> here
   limit 1;

  if nearest is not null and nearest <> p_venue then
    if exists (select 1 from arrivals a
                where a.user_id = uid and a.venue_id = nearest
                  and a.arrived_at > now() - interval '6 hours'
                  and (a.left_at is null or a.left_at > now() - interval '10 minutes')) then
      target := nearest;
      perform lock_visit(uid, target);
      select * into v from venues where id = target;
    else
      return jsonb_build_object('ok', false, 'reason', 'closer_venue', 'closer_venue_id', nearest);
    end if;
  end if;

  -- Once a day per venue, checked against the venue the check-in will go to.
  if checked_in_today(uid, target) then
    return jsonb_build_object('ok', false, 'reason', 'already_checked_in', 'venue_id', target);
  end if;

  select min(arrived_at) into arrived from arrivals
   where user_id = uid and venue_id = target and arrived_at > now() - interval '6 hours'
     and (left_at is null or left_at > now() - interval '10 minutes');
  if arrived is null then return jsonb_build_object('ok', false, 'reason', 'no_arrival'); end if;
  if arrived + make_interval(mins => dwell_minutes()) > now() then
    return jsonb_build_object('ok', false, 'reason', 'not_yet', 'venue_id', target,
                              'ready_at', arrived + make_interval(mins => dwell_minutes()));
  end if;

  select * into pend from checkins where user_id = uid and venue_id = target and status = 'pending'
     and created_at > now() - interval '3 hours' order by created_at desc limit 1;
  if found then
    cid := pend.id;
    update checkins set status = 'confirmed', confirmed_at = now(), method = 'auto', location = here,
                        dwell_from = least(pend.dwell_from, arrived)
     where id = cid;
  else
    insert into checkins (user_id, venue_id, location, status, dwell_from, confirmed_at, method)
    values (uid, target, here, 'confirmed', arrived, now(), 'auto')
    returning id into cid;
  end if;
  return finish_check_in(cid) || jsonb_build_object('venue_name', v.name, 'venue_id', target,
                                                     'redirected', target <> p_venue);
end;
$function$;
