-- Liebation in a phone's browser (Aubrey, Dec 31): someone at the brewery opens a link and plays
-- without installing Crackem. They must be inside the venue's geofence, like app players, so a link
-- sent to a friend at home doesn't let them in. No host: if the browser can't give a location, the
-- page sends them to the app.
--
-- Browser players are Supabase anonymous users ("guests"). Anonymous sign-ins must be switched on in
-- Authentication > Providers, and the per-IP limit raised in Authentication > Rate Limits (a taproom
-- on one Wi-Fi shares an address; the default is 30 an hour).
--
-- Guests play Liebation and nothing else. They never check in: a guest would use up check-in prizes
-- and inflate the check-in numbers. Instead the page confirms they're still here after the same 15
-- minutes, which is what lets them take a place. No coordinates are stored for a guest.
--
-- Off until dc_web_play = 1 (Liebation staff > Settings), or for one brewery with the key
-- dc_web_play:venue:<venue id>. Test breweries always allow it, with the night's room code.

insert into app_config (key, value) values ('dc_web_play', '0'), ('dc_web_app_ready', '0')
on conflict (key) do nothing;

create or replace function is_guest() returns boolean
language sql stable set search_path = public as $$
  select coalesce((auth.jwt()->>'is_anonymous')::boolean, false);
$$;

-- Guests let into a night (its root, so a rematch counts) through the page. No row, no joining.
create table if not exists dc_web_passes (
  user_id     uuid not null references auth.users(id) on delete cascade,
  root_night  bigint not null references dc_nights(id) on delete cascade,
  created_at  timestamptz not null default now(),
  primary key (user_id, root_night)
);
-- "Still at the brewery" confirmations: who, where and when. Never the coordinates.
create table if not exists dc_web_here (
  user_id   uuid not null references auth.users(id) on delete cascade,
  venue_id  text not null references venues(id) on delete cascade,
  at        timestamptz not null,
  primary key (user_id, venue_id, at)
);
alter table dc_web_passes enable row level security;
alter table dc_web_here enable row level security;

alter table dc_players drop constraint if exists dc_players_join_method_check;
alter table dc_players add constraint dc_players_join_method_check
  check (join_method in ('geofence', 'room_code', 'rematch', 'web'));

-- Where a browser says it is, next to a venue: here | far | vague. Same 150 m as the app. A browser
-- reading can be off by a lot (Wi-Fi only, or precise location switched off), so a reading that
-- can't rule the brewery out is vague ("try again"), never "you're not here".
create or replace function dc_web_geo(p_venue text, p_lat double precision, p_lon double precision, p_accuracy double precision)
returns text
language sql stable security definer set search_path = public as $$
  select case
    when p_lat is null or p_lon is null or v.location is null then 'vague'
    when coalesce(p_accuracy, 9999) > 250 and d.m - coalesce(p_accuracy, 9999) > 150 then 'far'
    when coalesce(p_accuracy, 9999) > 250 then 'vague'
    when d.m <= 150 then 'here'
    when d.m - p_accuracy <= 150 then 'vague'
    else 'far' end
    from venues v
    cross join lateral (select st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) as m) d
   where v.id = p_venue;
$$;

create or replace function dc_web_on(p_venue text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select v.test_owner is not null from venues v where v.id = p_venue), false)
         or coalesce(dc_cfg('dc_web_play', p_venue), 0) = 1;
$$;

-- A test brewery's night is also visible to a guest who came in with its room code.
create or replace function dc_visible(p_night dc_nights) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select v.test_owner is null or sees_test_venue(v.test_owner) from venues v where v.id = p_night.venue_id), false)
         or is_admin()
         or exists (select 1 from dc_web_passes w where w.user_id = auth.uid()
                      and w.root_night = coalesce(p_night.root_night_id, p_night.id));
$$;

-- The night a link points at, before anyone signs in: by room code, or a venue's current or next one.
create or replace function dc_web_night(p_code text default null, p_venue text default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  n dc_nights;
  v venues;
begin
  if nullif(trim(coalesce(p_code, '')), '') is not null then
    select * into n from dc_nights where room_code = upper(trim(p_code))
     order by (status in ('finished', 'cancelled')), starts_at desc limit 1;
  elsif p_venue is not null then
    select x.* into n from dc_nights x join venues t on t.id = x.venue_id
     where x.venue_id = p_venue and t.test_owner is null and t.status = 'active'
       and (x.status in ('lobby', 'live', 'paused')
            or (x.status = 'scheduled' and x.starts_at < dc_now() + interval '14 days')
            or (x.status = 'finished' and x.finished_at > dc_now() - interval '3 hours'))
     order by case when x.status in ('lobby', 'live', 'paused') then 0 when x.status = 'finished' then 2 else 1 end,
              x.starts_at
     limit 1;
  end if;
  if n.id is null then
    select * into v from venues where id = p_venue and test_owner is null and status = 'active';
    return case when v.id is not null then jsonb_build_object('night_id', null, 'venue_id', v.id, 'venue', v.name) end;
  end if;
  select * into v from venues where id = n.venue_id;
  return jsonb_build_object('night_id', n.id, 'venue_id', n.venue_id, 'venue', v.name, 'status', n.status,
    'starts_at', n.starts_at, 'opens_at', n.starts_at - (dc_set(n, 'dc_lobby_open_mins') * interval '1 minute'),
    'tz', venue_tz(n.venue_id), 'rounds', n.rounds, 'test', v.test_owner is not null,
    'players', (select count(*) from dc_players where night_id = n.id and left_at is null),
    'web', dc_web_on(n.venue_id), 'app_ready', coalesce(dc_cfg('dc_web_app_ready', n.venue_id), 0) = 1,
    'server_now', dc_now());
end $$;

-- "Can this browser tell we're at the brewery?" Used before signing anyone in, so people at home
-- never create a user, and by the page's location test (?check=1). Stores nothing.
create or replace function dc_web_check(p_night bigint, p_code text, p_lat double precision, p_lon double precision,
                                        p_accuracy double precision) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  n dc_nights;
  v venues;
begin
  select * into n from dc_nights where id = p_night;
  select * into v from venues where id = n.venue_id;
  if n.id is null or (v.test_owner is not null and upper(trim(coalesce(p_code, ''))) <> n.room_code) then
    return jsonb_build_object('result', 'not_found');
  end if;
  return jsonb_build_object('result', dc_web_geo(v.id, p_lat, p_lon, p_accuracy),
    'distance_m', round(st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography)));
end $$;

-- What's wrong with a guest's name, or null: short | long | chars | blocked.
create or replace function dc_web_name_problem(p text) returns text
language plpgsql stable security definer set search_path = public as $$
declare nm text := trim(coalesce(p, ''));
begin
  if length(nm) < 2 then return 'name_short'; end if;
  if length(nm) > 20 then return 'name_long'; end if;
  if nm !~ '^[[:alpha:]][[:alnum:] .''’-]*$' then return 'name_chars'; end if;
  if nickname_problem(regexp_replace(nm, '[^A-Za-z0-9 .-]', '', 'g')) = 'Please pick a different nickname.'
     or dc_blocked(nm, 'family') then
    return 'name_blocked';
  end if;
  return null;
end $$;

-- Join from the page. dc_join still does the joining (and checks the geofence again).
create or replace function dc_web_join(p_night bigint, p_code text, p_name text, p_adult boolean,
                                       p_lat double precision, p_lon double precision, p_accuracy double precision)
returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  n dc_nights;
  v venues;
  root bigint;
  geo text;
  why text;
  nm text := regexp_replace(trim(coalesce(p_name, '')), '\s+', ' ', 'g');
  label text;
begin
  if uid is null then return jsonb_build_object('ok', false, 'reason', 'signed_out'); end if;
  select * into n from dc_nights where id = p_night;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  select * into v from venues where id = n.venue_id;
  root := coalesce(n.root_night_id, n.id);
  if v.test_owner is not null and upper(trim(coalesce(p_code, ''))) <> n.room_code
     and not exists (select 1 from dc_web_passes where user_id = uid and root_night = root) then
    return jsonb_build_object('ok', false, 'reason', 'not_found');
  end if;
  if not dc_web_on(n.venue_id) then return jsonb_build_object('ok', false, 'reason', 'web_off'); end if;
  if p_adult is not true then return jsonb_build_object('ok', false, 'reason', 'adult'); end if;
  geo := dc_web_geo(n.venue_id, p_lat, p_lon, p_accuracy);
  if geo is distinct from 'here' then
    return jsonb_build_object('ok', false, 'reason', case geo when 'far' then 'too_far' else 'vague' end);
  end if;

  if is_guest() then
    why := dc_web_name_problem(nm);
    if why is not null then return jsonb_build_object('ok', false, 'reason', why); end if;
    -- Boards show "Sam R.": two of the same in one room would make the reveals unreadable.
    label := lower(trim(split_part(nm, ' ', 1) || ' ' || left(split_part(nm, ' ', 2), 1)));
    if exists (select 1 from dc_players p where p.night_id = p_night and p.user_id <> uid
                 and lower(rtrim(trivia_label(p.user_id), '.')) = label) then
      return jsonb_build_object('ok', false, 'reason', 'name_taken');
    end if;
    insert into profiles (id, trivia_name, board_name, trivia_hidden, birthdate_ok) values (uid, nm, 'name', false, true)
    on conflict (id) do update set trivia_name = excluded.trivia_name, board_name = 'name', trivia_hidden = false, birthdate_ok = true;
  end if;
  insert into dc_web_passes (user_id, root_night) values (uid, root) on conflict do nothing;
  return dc_join(p_night, p_lat, p_lon, null, false);
end $$;

-- The page calls this once a guest has been in for 15 minutes, and again each minute until it counts.
-- It takes the place of the app's confirmed check-in, so guests can place.
create or replace function dc_web_still_here(p_night bigint, p_lat double precision, p_lon double precision,
                                             p_accuracy double precision) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  n dc_nights;
  first_in timestamptz;
  geo text;
begin
  select * into n from dc_nights where id = p_night;
  if uid is null or n.id is null or not exists (select 1 from dc_players where night_id = p_night and user_id = uid and left_at is null) then
    return jsonb_build_object('ok', false, 'reason', 'not_joined');
  end if;
  if exists (select 1 from dc_web_here where user_id = uid and venue_id = n.venue_id and at > n.starts_at - interval '6 hours') then
    return jsonb_build_object('ok', true, 'already', true);
  end if;
  -- Time in the original night counts toward a rematch.
  select min(p.joined_at) into first_in from dc_players p join dc_nights o on o.id = p.night_id
   where p.user_id = uid and coalesce(o.root_night_id, o.id) = coalesce(n.root_night_id, n.id);
  if first_in + make_interval(mins => dwell_minutes()) > dc_now() then
    return jsonb_build_object('ok', false, 'reason', 'not_yet', 'ready_at', first_in + make_interval(mins => dwell_minutes()));
  end if;
  geo := dc_web_geo(n.venue_id, p_lat, p_lon, p_accuracy);
  if geo is distinct from 'here' then
    return jsonb_build_object('ok', false, 'reason', case geo when 'far' then 'too_far' else 'vague' end);
  end if;
  insert into dc_web_here (user_id, venue_id, at) values (uid, n.venue_id, dc_now()) on conflict do nothing;
  return jsonb_build_object('ok', true);
end $$;

-- Guests are signed-in users to the database, so what isn't Liebation is refused here, whatever
-- function they call. Only rows for the guest themself: a guest's phone can be the one that finishes
-- a night, which writes other players' rows.
create or replace function guest_blocked() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if is_guest() then raise exception 'Get the Crackem app to do that.' using errcode = '42501'; end if;
  return new;
end $$;
do $$ declare t text; begin
  foreach t in array array['checkins', 'arrivals', 'crackit_plays', 'incentive_redemptions', 'spin_results', 'trivia_rounds',
                           'venue_reports', 'attribute_reports', 'event_read_requests', 'email_link_codes', 'plus_members',
                           'venues', 'checkin_refusals'] loop
    execute format('drop trigger if exists guest_blocked on %I', t);
    execute format('create trigger guest_blocked before insert on %I for each row execute function guest_blocked()', t);
  end loop;
end $$;

-- A guest joins only through dc_web_join (which leaves a pass), and is recorded as a browser player.
create or replace function dc_players_guest() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if is_guest() and new.user_id = auth.uid() and new.join_method = 'geofence' then
    if not exists (select 1 from dc_web_passes w join dc_nights n on n.id = new.night_id
                    where w.user_id = new.user_id and w.root_night = coalesce(n.root_night_id, n.id)) then
      raise exception 'Join from the game link.' using errcode = '42501';
    end if;
    new.join_method := 'web';
  end if;
  return new;
end $$;
drop trigger if exists dc_players_guest on dc_players;
create trigger dc_players_guest before insert on dc_players for each row execute function dc_players_guest();

-- Same as before, plus: a browser player confirmed here (dc_web_here) can place.
create or replace function dc_finish(p_night bigint) returns void
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  cnt int;
  r record;
begin
  select * into n from dc_nights where id = p_night;
  -- Eligible: a confirmed check-in here on the night's local date, or confirmed from 6 hours
  -- before the start to the end (a night that runs past midnight). Browser players: the page's
  -- 15-minute "still here" instead. Staff never place.
  update dc_players p set
    is_admin = exists (select 1 from admins a where a.user_id = p.user_id),
    eligible = p.left_at is null and not exists (select 1 from admins a where a.user_id = p.user_id)
               and (checked_in_today(p.user_id, n.venue_id, n.starts_at)
                    or exists (select 1 from checkins c where c.user_id = p.user_id and c.venue_id = n.venue_id
                                 and c.status = 'confirmed'
                                 and c.confirmed_at between n.starts_at - interval '6 hours' and greatest(dc_now(), now()))
                    or exists (select 1 from dc_web_here h where h.user_id = p.user_id and h.venue_id = n.venue_id
                                 and h.at between n.starts_at - interval '6 hours' and greatest(dc_now(), now()))),
    place = null
   where p.night_id = p_night;
  update dc_players p set place = rk.pl
    from (select user_id, row_number() over (order by score desc, fooled_total desc, joined_at, user_id) pl
            from dc_players where night_id = p_night and eligible) rk
   where p.night_id = p_night and p.user_id = rk.user_id;
  update dc_nights set winner_user_id = (select user_id from dc_players where night_id = p_night and place = 1)
   where id = p_night;

  -- Bill: non-staff players who wrote at least one fake. Settings come from the night's snapshot.
  select count(distinct f.user_id) into cnt
    from dc_fakes f join dc_night_questions nq on nq.id = f.nq_id
    join dc_players p on p.night_id = nq.night_id and p.user_id = f.user_id
   where nq.night_id = p_night and f.kind = 'player' and not p.is_admin;
  -- A rematch is free and isn't billed: its bill row is $0 with no players counted.
  if n.parent_night_id is not null then cnt := 0; end if;
  insert into dc_bills (night_id, player_count, rate_cents, free_under, cap_cents, no_charge, amount_cents)
  values (p_night, cnt, dc_set(n, 'dc_rate_cents'), dc_set(n, 'dc_free_under'), dc_set(n, 'dc_cap_cents'),
          n.no_charge or n.parent_night_id is not null,
          case when n.no_charge or n.parent_night_id is not null or cnt < dc_set(n, 'dc_free_under') then 0
               else least(cnt * dc_set(n, 'dc_rate_cents'), dc_set(n, 'dc_cap_cents')) end)
  on conflict (night_id) do nothing;

  update dc_nights set status = 'finished', phase = 'final', phase_ends_at = null, finished_at = dc_now()
   where id = p_night;
  perform dc_league_night(p_night);   -- city league: this night's scores and the month's standings
  -- Badges after the night counts as finished, so tonight's top 3 finish counts (before, a first
  -- top-3 finish only showed up at the player's next badge check).
  for r in select user_id from dc_players where night_id = p_night and place <= 3 loop
    perform award_badges(r.user_id);
  end loop;
  -- Offer a rematch: allowed for this night, switched on, and the original night still has one left.
  if n.rematch_allowed and dc_set(n, 'dc_rematch_on') = 1
     and (select count(*) from dc_nights x where x.root_night_id = coalesce(n.root_night_id, n.id)) < dc_set(n, 'dc_rematch_max') then
    update dc_nights set rematch_state = 'voting',
           rematch_ends_at = dc_now() + (dc_set(n, 'dc_rematch_window_secs') * interval '1 second'),
           rematch_decide_at = dc_now() + ((dc_set(n, 'dc_rematch_window_secs') - dc_set(n, 'dc_rematch_decide_secs')) * interval '1 second'),
           phase_ends_at = dc_now() + ((dc_set(n, 'dc_rematch_window_secs') - dc_set(n, 'dc_rematch_decide_secs')) * interval '1 second')
     where id = p_night;
  end if;
end $$;

-- Same as before, except that browser players aren't counted as Crackem accounts.
create or replace function admin_kpis(p_from timestamptz, p_to timestamptz) returns jsonb
language sql stable security definer set search_path = public as $$
  with staff as (select user_id from admins),
  real_venues as (select id, market_id from venues where test_owner is null),
  ci as (
    select c.* , v.market_id from checkins c join real_venues v on v.id = c.venue_id
     where c.status = 'confirmed' and c.confirmed_at >= p_from and c.confirmed_at < p_to
       and c.user_id not in (select user_id from staff)),
  started as (
    select c.* from checkins c join real_venues v on v.id = c.venue_id
     where c.created_at >= p_from and c.created_at < p_to and c.user_id not in (select user_id from staff)),
  tr as (
    select r.* from trivia_rounds r join real_venues v on v.id = r.venue_id
     where r.finished_at >= p_from and r.finished_at < p_to and r.user_id not in (select user_id from staff)),
  ck as (
    select p.* from crackit_plays p
     where p.started_at >= p_from and p.started_at < p_to and p.user_id not in (select user_id from staff)
       and (p.venue_id is null or p.venue_id in (select id from real_venues))),
  sp as (
    select s.* from spin_results s join real_venues v on v.id = s.venue_id
     where s.spun_at >= p_from and s.spun_at < p_to and s.user_id not in (select user_id from staff)),
  dn as (
    select n.* from dc_nights n join real_venues v on v.id = n.venue_id
     where n.status = 'finished' and n.finished_at >= p_from and n.finished_at < p_to
       and n.parent_night_id is null),          -- rematches aren't counted as nights
  dp as (select p.* from dc_players p join dn on dn.id = p.night_id where not p.is_admin),
  rep as (
    select r.* from venue_reports r
     where r.created_at >= p_from and r.created_at < p_to and r.user_id not in (select user_id from staff)),
  active as (
    select user_id from ci union select user_id from tr union select user_id from ck
    union select user_id from sp union select user_id from dp union select user_id from rep),
  ci_users as (select user_id, count(*) n from ci group by 1)
  select jsonb_build_object(
    'new_accounts', (select count(*) from profiles where created_at >= p_from and created_at < p_to
                       and id not in (select user_id from staff)
                       and id not in (select id from auth.users where is_anonymous)),
    'total_accounts', (select count(*) from profiles where created_at < p_to and id not in (select user_id from staff)
                       and id not in (select id from auth.users where is_anonymous)),
    'active_users', (select count(*) from active),
    'checkins', (select count(*) from ci),
    'checkin_users', (select count(*) from ci_users),
    'repeat_users', (select count(*) from ci_users where n >= 2),
    'checkin_venues', (select count(distinct venue_id) from ci),
    'checkins_auto', (select count(*) from ci where method in ('auto', 'departure')),
    'checkins_tap', (select count(*) from ci where method = 'tap'),
    'checkins_started', (select count(*) from started),
    'first_checkins', (select count(distinct user_id) from ci where not exists (
                         select 1 from checkins o where o.user_id = ci.user_id and o.status = 'confirmed' and o.confirmed_at < p_from)),
    'checkins_by_market', (select coalesce(jsonb_object_agg(market_id, n), '{}') from
                             (select coalesce(m.name, ci.market_id) market_id, count(*) n from ci left join markets m on m.id = ci.market_id group by 1) x),
    'top_venues', (select coalesce(jsonb_agg(jsonb_build_object('venue', v.name, 'checkins', x.n) order by x.n desc, v.name), '[]')
                     from (select venue_id, count(*) n from ci group by 1 order by 2 desc limit 5) x join venues v on v.id = x.venue_id),
    'trivia_rounds', (select count(*) from tr),
    'trivia_players', (select count(distinct user_id) from tr),
    'trivia_venues', (select count(distinct venue_id) from tr),
    'trivia_avg_correct', (select round(avg(correct), 1) from tr),
    'crackit_plays', (select count(*) from ck),
    'crackit_players', (select count(distinct user_id) from ck),
    'crackit_solved', (select count(*) from ck where solved),
    'spins', (select count(*) from sp),
    'spin_prizes', (select count(*) from sp where is_prize),
    'spin_prizes_redeemed', (select count(*) from sp where is_prize and redeemed_at is not null),
    'incentive_redemptions', (select count(*) from incentive_redemptions r
                                where r.redeemed_at >= p_from and r.redeemed_at < p_to and r.user_id not in (select user_id from staff)),
    'dc_nights', (select count(*) from dn),
    'dc_players', (select count(*) from dp),
    'reports', (select count(*) from rep),
    'breweries_added', (select count(*) from venues where created_at >= p_from and created_at < p_to
                          and added_by is not null and added_by not in (select user_id from staff)),
    'plus_active', (select count(*) from plus_members where status = 'active' and coalesce(valid_until, p_to) >= p_to),
    'staff_checkins', (select count(*) from checkins c where c.status = 'confirmed' and c.confirmed_at >= p_from
                         and c.confirmed_at < p_to and c.user_id in (select user_id from staff)),
    'staff_trivia_rounds', (select count(*) from trivia_rounds r where r.finished_at >= p_from and r.finished_at < p_to
                              and r.user_id in (select user_id from staff))
  );
$$;

revoke all on function is_guest(), dc_web_geo(text, double precision, double precision, double precision), dc_web_on(text),
  dc_web_name_problem(text), guest_blocked(), dc_players_guest(), dc_finish(bigint) from public, anon, authenticated;
revoke all on function dc_web_night(text, text), dc_web_check(bigint, text, double precision, double precision, double precision),
  dc_web_join(bigint, text, text, boolean, double precision, double precision, double precision),
  dc_web_still_here(bigint, double precision, double precision, double precision) from public, anon, authenticated;
grant execute on function dc_web_night(text, text), dc_web_check(bigint, text, double precision, double precision, double precision)
  to anon, authenticated;
grant execute on function dc_web_join(bigint, text, text, boolean, double precision, double precision, double precision),
  dc_web_still_here(bigint, double precision, double precision, double precision) to authenticated;
