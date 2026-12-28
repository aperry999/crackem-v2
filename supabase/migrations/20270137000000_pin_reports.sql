-- Pin problems surface on their own (Aubrey, Dec 27). David tapped Check in at Brewlando Brewing
-- from 124 m north of its pin (the pin was on Hoffner Ave, the building is set back) and the
-- app said he was too far. A refused check-in left no trace, so this was only found because he
-- mentioned it. Now:
--   * Every "too far" from check_in, confirm_check_in and auto_check_in within 2 km is logged in
--     checkin_refusals (distance and direction from the pin, not the position itself), and the
--     answer carries distance_m so the app can ask "Are you at X?".
--   * report_pin: the person says they're at the brewery. It files a location_wrong report through
--     suggest_update (same rate limit, same email to Aubrey) with their position, so the email can
--     show a suggested pin and a map link. Pins are never moved automatically.
--   * Refusals are deleted after 90 days.

create table if not exists checkin_refusals (
  id          bigint generated always as identity primary key,
  user_id     uuid not null,
  venue_id    text not null references venues(id) on delete cascade,
  source      text not null check (source in ('tap', 'confirm', 'auto')),
  distance_m  int not null,
  bearing_deg int,
  created_at  timestamptz not null default now()
);
create index if not exists checkin_refusals_venue on checkin_refusals (venue_id, created_at desc);
alter table checkin_refusals enable row level security;   -- no policies: written by the functions below

-- The "too far" answer, logged. Direction is degrees clockwise from north, as seen from the pin.
create or replace function checkin_too_far(p_user uuid, p_venue venues, p_lat double precision,
                                           p_lon double precision, p_source text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare
  here geography := st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography;
  d int;
begin
  if p_venue.location is null then return jsonb_build_object('ok', false, 'reason', 'too_far'); end if;
  d := round(st_distance(p_venue.location, here));
  if d <= 2000 and p_user is not null then
    insert into checkin_refusals (user_id, venue_id, source, distance_m, bearing_deg)
    values (p_user, p_venue.id, p_source, d,
            round(degrees(st_azimuth(p_venue.location::geometry, here::geometry)))::int);
  end if;
  return jsonb_build_object('ok', false, 'reason', 'too_far', 'distance_m', d, 'venue_name', p_venue.name);
end $$;
revoke all on function checkin_too_far(uuid, venues, double precision, double precision, text) from public, anon, authenticated;

create or replace function public.check_in(p_venue text, p_lat double precision, p_lon double precision, p_mocked boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
    return checkin_too_far(uid, v, p_lat, p_lon, 'tap');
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
$function$;

create or replace function public.confirm_check_in(p_checkin bigint, p_lat double precision, p_lon double precision, p_mocked boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
    return checkin_too_far(auth.uid(), v, p_lat, p_lon, 'confirm');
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
$function$;

create or replace function public.auto_check_in(p_venue text, p_lat double precision, p_lon double precision, p_mocked boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
    return checkin_too_far(uid, v, p_lat, p_lon, 'auto');
  end if;

  -- Nearest active venue to where the phone actually is wins.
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

-- "I'm at the brewery": files a pin report with their position. Within 2 km of the pin only.
create or replace function report_pin(p_venue text, p_lat double precision, p_lon double precision,
                                      p_accuracy double precision default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare
  v venues;
  d int;
  note text;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select * into v from venues where id = p_venue;
  if not found or v.location is null then raise exception 'unknown venue'; end if;
  d := round(st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography));
  if d > 2000 then return jsonb_build_object('ok', false, 'reason', 'too_far_to_report'); end if;
  note := 'From the app: they were refused as too far (' || d || ' m from the pin'
          || coalesce(', phone accuracy ' || round(p_accuracy) || ' m', '') || ') and say they are at the brewery.';
  return suggest_update(p_venue, 'location_wrong',
                        'pin:' || round(p_lat::numeric, 6) || ',' || round(p_lon::numeric, 6), note);
end $$;
revoke all on function report_pin(text, double precision, double precision, double precision) from public, anon;
grant execute on function report_pin(text, double precision, double precision, double precision) to authenticated;

create or replace function checkin_refusals_cleanup() returns void
language sql volatile security definer set search_path = public as $$
  delete from checkin_refusals where created_at < now() - interval '90 days';
$$;
revoke all on function checkin_refusals_cleanup() from public, anon, authenticated;
select cron.schedule('checkin-refusals-cleanup', '47 8 * * *', 'select public.checkin_refusals_cleanup()');

-- The report email shows the suggested pin for pin reports.
create or replace function public.email_venue_report()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v venues;
  what text;
  done text;
  checkins_after int;
  last_visit timestamptz;
  pin text;
  refused int;
  refused_near int;
begin
  if old.outcome is not null or new.outcome is null then return new; end if;
  select * into v from venues where id = new.venue_id;

  if new.kind = 'closed' then
    select count(*), max(confirmed_at) into checkins_after, last_visit
      from checkins where venue_id = v.id and status = 'confirmed' and confirmed_at > now() - interval '30 days';
    done := case
      when new.outcome = 'hidden' then
        'It''s hidden from the app now. Please check whether it''s really closed.' || chr(10) || chr(10)
        || 'If it''s still open, turn it back on here (opens a page with a button):' || chr(10)
        || (select value from app_config where key = 'reopen_page') || '?t=' || new.reopen_token || chr(10) || chr(10)
        || 'If it is closed, there''s nothing to do. It stays hidden.'
      when v.status <> 'active' then
        'It was already hidden (status ' || v.status || '). Nothing to do.'
      when v.reopened_at > now() - interval '30 days' then
        'NOT hidden: support turned it back on ' || to_char(v.reopened_at, 'Mon DD') || '. If it really has closed now, '
        || 'set it to Closed for good in Edit listing in the app.'
      else
        'NOT hidden: this person has already hidden 3 breweries today. If it really is closed, '
        || 'set it to Closed for good in Edit listing in the app.' end;
    perform email_to(coalesce((select value from app_config where key = 'support_email'), 'support@crackem.beer'),
      'Crackem: reported closed: ' || v.name || ' (' || coalesce(v.town, v.market_id) || ')',
      'A Crackem user says ' || v.name || ' is closed for good.' || chr(10) || chr(10)
      || coalesce('What they wrote: "' || new.note || '"' || chr(10) || chr(10), '')
      || done || chr(10) || chr(10)
      || 'Brewery: ' || v.name || coalesce(', ' || coalesce(v.address, v.town), '') || chr(10)
      || coalesce('Website: ' || v.website || chr(10), '')
      || coalesce('Instagram: https://instagram.com/' || ltrim(v.instagram_handle, '@') || chr(10), '')
      || 'Check-ins in the last 30 days: ' || checkins_after
      || coalesce(' (last ' || to_char(last_visit at time zone 'America/New_York', 'Mon DD') || ')', '') || chr(10)
      || 'Reported ' || to_char(new.created_at at time zone 'America/New_York', 'Mon DD, HH12:MI AM') || ' ET. Id ' || v.id || ', ' || v.market_id);
    return new;
  end if;

  what := case new.kind
    when 'hours_wrong' then 'says the hours are wrong'
    when 'hours_right' then 'confirmed the hours'
    when 'dogs' then 'says dogs: ' || replace(new.value, '_', ' ')
    when 'kids' then 'says kids: ' || case new.value when 'adults_only' then '21+ only' else new.value end
    when 'location_wrong' then 'says the address or pin is wrong'
    else 'sent a note' end;
  -- Pin reports from the app carry the person's position: show both points and recent refusals.
  if new.kind = 'location_wrong' then
    select count(*), round(percentile_cont(0.5) within group (order by distance_m))
      into refused, refused_near
      from checkin_refusals where venue_id = v.id and created_at > now() - interval '90 days';
    if new.value like 'pin:%' then
      pin := 'Where they were: ' || substr(new.value, 5) || '  https://www.google.com/maps?q=' || substr(new.value, 5) || chr(10)
          || 'Current pin: ' || round(st_y(v.location::geometry)::numeric, 6) || ',' || round(st_x(v.location::geometry)::numeric, 6)
          || '  https://www.google.com/maps?q=' || round(st_y(v.location::geometry)::numeric, 6) || ',' || round(st_x(v.location::geometry)::numeric, 6) || chr(10);
    end if;
    pin := coalesce(pin, '') || 'Check-ins refused as too far here in the last 90 days: ' || refused
        || coalesce(' (typically ' || refused_near || ' m from the pin)', '') || chr(10)
        || 'To move the pin: Edit listing in the app, or ask Claude with the position above.' || chr(10) || chr(10);
  end if;
  done := case new.outcome
    when 'applied' then 'DONE AUTOMATICALLY: it shows in the app now. Nothing to do unless it looks wrong.'
    else 'NEEDS YOU: if it''s right, open ' || v.name || ' in the Crackem app and tap Edit listing (only you see that button).' end;
  perform email_aubrey(
    'Crackem update: ' || v.name || ' (' || coalesce(v.town, v.market_id) || ')',
    'A Crackem user ' || what || ' at ' || v.name || '.' || chr(10) || chr(10)
    || coalesce('What they wrote: "' || new.note || '"' || chr(10) || chr(10), '')
    || coalesce(pin, '')
    || done || chr(10) || chr(10)
    || 'Venue: ' || v.name || ', ' || coalesce(v.address, v.town, '') || ' (id ' || v.id || ', ' || v.market_id || ')' || chr(10)
    || 'Hours source: ' || coalesce(v.hours_source, 'none') || coalesce(', website ' || v.website, '') || chr(10)
    || 'Database editor: https://supabase.com/dashboard/project/dxdeqsoixtrbxyyhefdg/editor');
  return new;
end;
$function$;
