-- Dwell-time check-ins (Aubrey, 2026-12-01: "auto arrival + 15-min timer").
--
-- A check-in counts once the person has been at the brewery for 15 minutes.
--  * People who turn on arrival detection (opt-in "Always" location) have their arrival
--    time recorded by the phone when they walk in, so a check-in tapped 15+ minutes after
--    arriving counts straight away. Time spent before opening the app is credited.
--  * Everyone else starts a 15-minute timer when they tap Check in and confirms when the
--    phone reminds them. The server checks they're still within 150 m.
-- Fake-GPS locations (Android reports them) are refused. Rewards and city progress only
-- count confirmed check-ins.

create or replace function dwell_minutes() returns int language sql immutable as $$ select 15 $$;

-- Arrivals the phone reported (geofence enter/exit). One open row per person per venue.
create table arrivals (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references auth.users(id) on delete cascade,
  venue_id    text not null references venues(id),
  arrived_at  timestamptz not null,
  left_at     timestamptz,
  created_at  timestamptz not null default now()
);
create index arrivals_user_idx on arrivals (user_id, venue_id, arrived_at desc);
alter table arrivals enable row level security;
create policy "own arrivals" on arrivals for select using (user_id = auth.uid());

alter table checkins
  add column status       text not null default 'confirmed' check (status in ('pending', 'confirmed')),
  add column dwell_from   timestamptz,
  add column confirmed_at timestamptz;
update checkins set confirmed_at = created_at where confirmed_at is null;

-- The 20 nearest pinned venues, for the phone's geofences (iOS allows 20 regions per app).
create or replace function geofence_venues(p_lat double precision, p_lon double precision, p_limit int default 20)
returns table (venue_id text, lat double precision, lon double precision)
language sql stable as $$
  select v.id, st_y(v.location::geometry), st_x(v.location::geometry)
  from venues v
  where v.status = 'active' and v.location is not null
  order by v.location <-> st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography
  limit least(p_limit, 20);
$$;

-- Phone reports walking into a venue's geofence. p_at is when the phone saw it (events can
-- arrive late); it must be within the last hour and the reported position near the venue.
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

create or replace function record_departure(p_venue text, p_at timestamptz default now())
returns void
language sql security definer set search_path = public as $$
  update arrivals set left_at = least(coalesce(p_at, now()), now())
   where user_id = auth.uid() and venue_id = p_venue and left_at is null;
$$;

-- What a confirmed check-in returns: city progress plus maybe a surprise reward.
create or replace function finish_check_in(p_checkin bigint)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  c checkins;
  v venues;
  first_visit boolean;
  prog record;
  r rewards;
  gid bigint;
begin
  select * into c from checkins where id = p_checkin;
  select * into v from venues where id = c.venue_id;
  first_visit := not exists (select 1 from checkins where user_id = c.user_id and venue_id = c.venue_id
                               and status = 'confirmed' and id <> c.id);
  select * into prog from city_progress(v.market_id);

  -- Surprise reward: at most one a week per person, only when the switch is on for them.
  if flag_on('surprise_rewards') and not exists (
       select 1 from reward_grants where user_id = c.user_id and created_at > now() - interval '7 days') then
    select * into r from rewards
     where active and funded_by = 'crackem'
       and (venue_id is null or venue_id = c.venue_id)
       and (market_id is null or market_id = v.market_id)
       and random() < chance
     order by venue_id nulls last, random()
     limit 1;
    if found then
      insert into reward_grants (user_id, reward_id, checkin_id, venue_id, code, expires_at)
      values (c.user_id, r.id, c.id, c.venue_id,
              upper(substr(md5(gen_random_uuid()::text), 1, 7)),
              now() + make_interval(hours => r.valid_hours))
      returning id into gid;
    end if;
  end if;

  return jsonb_build_object('ok', true, 'pending', false, 'checkin_id', c.id, 'first_visit', first_visit,
                            'visited', prog.visited, 'total', prog.total, 'reward_grant_id', gid);
end;
$$;
revoke execute on function finish_check_in(bigint) from public, anon, authenticated;

-- Check in. Must be within 150 m; one confirmed check-in per venue per 4 hours.
-- Counts now if the person arrived 15+ minutes ago (arrival detection); otherwise starts a
-- pending check-in and returns ready_at, when confirm_check_in will accept it.
drop function if exists check_in(text, double precision, double precision);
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
  if exists (select 1 from checkins where user_id = uid and venue_id = p_venue and status = 'confirmed'
             and confirmed_at > now() - interval '4 hours') then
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

-- Confirm a pending check-in once its 15 minutes are up, from a fresh location reading.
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
  if exists (select 1 from checkins where user_id = c.user_id and venue_id = c.venue_id and status = 'confirmed'
             and confirmed_at > now() - interval '4 hours') then
    return jsonb_build_object('ok', false, 'reason', 'already_checked_in');
  end if;
  update checkins set status = 'confirmed', confirmed_at = now() where id = c.id;
  return finish_check_in(c.id);
end;
$$;

-- City progress counts confirmed check-ins only.
create or replace function city_progress(p_market text)
returns table (visited int, total int)
language sql stable security definer set search_path = public as $$
  select (select count(distinct c.venue_id)::int
            from checkins c join venues v on v.id = c.venue_id
           where c.user_id = auth.uid() and c.status = 'confirmed'
             and v.market_id = p_market and v.status = 'active'),
         (select count(*)::int from venues where market_id = p_market and status = 'active');
$$;
