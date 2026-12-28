-- Arrivals count only within 150 m, the same limit as check_in and auto_check_in (Aubrey, Dec 22).
-- At 250 m, Gogo's phone logged an arrival at KP's while she sat 244 m away at the next spot; when
-- she later passed KP's and left, the departure path credited a 46-minute visit there.
-- Applied to the live database on Dec 22.
CREATE OR REPLACE FUNCTION public.record_arrival(p_venue text, p_lat double precision, p_lon double precision, p_at timestamp with time zone DEFAULT now(), p_mocked boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
  if st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) > 150 then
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
$function$;
