-- Brewery incentives (Aubrey, Dec 2; same as the current app). A brewery offers one incentive
-- (e.g. "$1 off your first pint"). It shows on the brewery's home card and page, green when you
-- can use it and red while it's resting. Using it: the app checks you're at the brewery, asks
-- "Redeem now?", then shows a screen for the bartender, who taps Redeem. After that it's
-- unavailable to you for the brewery's redemption days; the app reminds you when it's back.
--
-- Redeeming also checks you in, with no 15-minute wait (Aubrey, Dec 2), and arriving at a brewery
-- whose incentive is yours to use sends a notification (the app asks arrival_incentive).
--
-- Behind the flag 'brewery_incentives' (off for everyone, on for Aubrey via flag_users) until
-- Aubrey turns it on.

create table if not exists venue_incentives (
  id            bigint generated always as identity primary key,
  venue_id      text not null unique references venues(id) on delete cascade,  -- one per brewery
  title         text not null check (length(trim(title)) between 2 and 80),
  details       text check (length(details) <= 300),     -- fine print: "one per visit, not with other offers"
  redeem_days   int not null default 30 check (redeem_days between 1 and 365),
  active        boolean not null default true,
  updated_at    timestamptz not null default now()
);
create table if not exists incentive_redemptions (
  id            bigint generated always as identity primary key,
  incentive_id  bigint not null references venue_incentives(id) on delete cascade,
  user_id       uuid not null references auth.users(id) on delete cascade,
  redeemed_at   timestamptz not null default now(),
  redeem_days   int not null                              -- as it was when used
);
create index if not exists incentive_redemptions_user_idx on incentive_redemptions (user_id, incentive_id, redeemed_at desc);
alter table venue_incentives enable row level security;
alter table incentive_redemptions enable row level security;
drop policy if exists "own redemptions" on incentive_redemptions;
create policy "own redemptions" on incentive_redemptions for select using (user_id = auth.uid());
-- venue_incentives: read through incentive_status (flag-gated), no direct client access.

insert into flags (key, enabled, note) values
  ('brewery_incentives', false, 'Brewery incentives on cards and pages; on for Aubrey via flag_users')
on conflict (key) do nothing;
insert into flag_users (key, user_id) select 'brewery_incentives', user_id from admins
on conflict do nothing;

alter table checkins drop constraint if exists checkins_method_check;
alter table checkins add constraint checkins_method_check check (method in ('tap', 'auto', 'departure', 'incentive'));

-- When you can use an incentive again: null = now.
create or replace function incentive_available_at(p_incentive bigint, p_user uuid)
returns timestamptz
language sql stable security definer set search_path = public as $$
  select nullif(greatest(max(r.redeemed_at + make_interval(days => r.redeem_days)), now()), now())
    from incentive_redemptions r
   where r.incentive_id = p_incentive and r.user_id = p_user;
$$;
revoke execute on function incentive_available_at(bigint, uuid) from public, anon, authenticated;

-- The incentives at these breweries, with when each is yours to use (available_at null = now).
create or replace function incentive_status(p_venues text[])
returns table (venue_id text, incentive_id bigint, title text, details text, redeem_days int, available_at timestamptz)
language sql stable security definer set search_path = public as $$
  select i.venue_id, i.id, i.title, i.details, i.redeem_days,
         case when auth.uid() is null then null else incentive_available_at(i.id, auth.uid()) end
    from venue_incentives i join venues v on v.id = i.venue_id
   where i.active and v.status = 'active' and i.venue_id = any(p_venues)
     and flag_on('brewery_incentives');
$$;
grant execute on function incentive_status(text[]) to anon, authenticated;

-- Check (p_commit false) or redeem (p_commit true, the bartender's tap). Both need you within
-- 150 m of the brewery (the check-in distance) and the incentive available to you.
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
  if not found then return jsonb_build_object('ok', false, 'reason', 'gone'); end if;
  select * into v from venues where id = i.venue_id;
  if p_mocked then return jsonb_build_object('ok', false, 'reason', 'mock_location'); end if;
  if v.location is null or p_lat is null
     or st_distance(v.location, here) > 150 then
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
  if not exists (select 1 from checkins where user_id = uid and venue_id = i.venue_id and status = 'confirmed'
                 and confirmed_at > now() - interval '4 hours') then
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
grant execute on function redeem_incentive(bigint, float8, float8, boolean, boolean) to authenticated;

-- Just arrived (geofence): the incentive here if it's yours to use now, so the app can say so.
create or replace function arrival_incentive(p_venue text)
returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('incentive_id', s.incentive_id, 'title', s.title, 'venue_name', v.name)
    from incentive_status(array[p_venue]) s join venues v on v.id = s.venue_id
   where s.available_at is null and auth.uid() is not null;
$$;
grant execute on function arrival_incentive(text) to authenticated;

-- Staff set a brewery's incentive from Edit listing (until breweries can log in and set their own).
-- p_title null or '' removes it (redemption history is kept while the row exists; removing it
-- turns it off rather than deleting).
create or replace function admin_set_incentive(p_venue text, p_title text, p_details text, p_days int)
returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if nullif(trim(p_title), '') is null then
    update venue_incentives set active = false, updated_at = now() where venue_id = p_venue;
    return jsonb_build_object('ok', true, 'active', false);
  end if;
  insert into venue_incentives (venue_id, title, details, redeem_days, active)
  values (p_venue, trim(p_title), nullif(trim(p_details), ''), coalesce(p_days, 30), true)
  on conflict (venue_id) do update set title = excluded.title, details = excluded.details,
    redeem_days = excluded.redeem_days, active = true, updated_at = now();
  return jsonb_build_object('ok', true, 'active', true);
end;
$$;
grant execute on function admin_set_incentive(text, text, text, int) to authenticated;

-- Staff see the incentive (on or off) in Edit listing.
create or replace function admin_get_incentive(p_venue text)
returns table (title text, details text, redeem_days int, active boolean)
language sql stable security definer set search_path = public as $$
  select title, details, redeem_days, active from venue_incentives where venue_id = p_venue and is_admin();
$$;
grant execute on function admin_get_incentive(text) to authenticated;
