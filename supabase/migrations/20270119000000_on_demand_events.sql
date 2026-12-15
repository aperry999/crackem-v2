-- On-demand events (Aubrey's spec, Dec 12; built Dec 15). Opening the app near breweries queues
-- reads of their Instagram/website; a worker outside the app does the reading and writes events
-- the same way the nightly run does. Markets have a refresh tier: pinned (Orlando) and earned
-- markets get the nightly run, everything else is on-demand, and on-demand events not refreshed
-- in 14 days are hidden (gone_at) until a read brings them back.

alter table venues add column if not exists events_read_at timestamptz;   -- last checkup read (found or not)
alter table venues add column if not exists ig_lookup_at timestamptz;     -- last Instagram handle lookup from the website

alter table markets add column if not exists refresh_tier text not null default 'on_demand'
  check (refresh_tier in ('pinned', 'earned', 'on_demand'));
alter table markets add column if not exists tier_changed_at timestamptz;
update markets set refresh_tier = 'pinned', tier_changed_at = now() where id = 'orlando' and refresh_tier <> 'pinned';

create table if not exists event_read_queue (
  venue_id text primary key references venues(id) on delete cascade,
  priority text not null check (priority in ('high', 'low')),
  requested_at timestamptz not null default now(),
  started_at timestamptz,
  finished_at timestamptz,
  found int,
  error text,
  attempts int not null default 0
);
create index if not exists event_read_queue_todo on event_read_queue (priority, requested_at) where finished_at is null;
alter table event_read_queue enable row level security;

create table if not exists event_read_requests (
  id bigint generated always as identity primary key,
  user_id uuid references auth.users(id) on delete set null,
  lat numeric(6,2), lon numeric(6,2),          -- rounded to ~1 km: enough to place a city, no more
  market_id text,
  requested_at timestamptz not null default now(),
  queued_high int not null default 0,
  queued_low int not null default 0
);
create index if not exists event_read_requests_market on event_read_requests (market_id, requested_at);
alter table event_read_requests enable row level security;

-- Posts already read on demand, so a re-read only sends new posts to Claude.
create table if not exists event_read_posts (
  post_id text primary key,
  venue_id text not null references venues(id) on delete cascade,
  read_at timestamptz not null default now()
);
alter table event_read_posts enable row level security;

alter table venue_site_flags drop constraint if exists venue_site_flags_kind_check;
alter table venue_site_flags add constraint venue_site_flags_kind_check
  check (kind in ('unreachable', 'closed', 'parked_domain', 'other_business', 'ig_guess'));

insert into flags (key, enabled, note) values ('on_demand_events', false, 'Read events when people open the app nearby')
on conflict (key) do nothing;
insert into flag_users (key, user_id) select 'on_demand_events', user_id from admins on conflict do nothing;

insert into app_config (key, value) values
  ('event_reads_now_max', '5'),        -- immediate reads per request
  ('event_reads_radius_mi', '10'),     -- the nearby list
  ('event_reads_area_mi', '20'),       -- the group run
  ('event_reads_fresh_hours', '24'),
  ('event_reads_daily_max', ''),       -- ceiling on immediate reads a day, all areas ('' = none yet)
  ('event_reads_area_daily_max', ''),  -- same, per market
  ('event_stale_days', '14')
on conflict (key) do nothing;

create or replace function cfg_int(p_key text, p_default int) returns int
language sql stable security definer set search_path = public as $$
  select coalesce((select nullif(trim(value), '')::int from app_config where key = p_key), p_default);
$$;

-- Venues worth reading: not a test brewery, not refreshed nightly, and something to read
-- (a handle, or a website whose handle lookup isn't a recent miss).
create or replace function event_read_candidate(v venues) returns boolean
language sql stable security definer set search_path = public as $$
  select v.status = 'active' and v.test_owner is null and v.location is not null
     and coalesce((select m.refresh_tier from markets m where m.id = v.market_id), 'on_demand') = 'on_demand'
     and (v.events_read_at is null
          or v.events_read_at < now() - make_interval(hours => cfg_int('event_reads_fresh_hours', 24)))
     and (v.instagram_handle is not null
          or (v.website is not null and (v.ig_lookup_at is null or v.ig_lookup_at < now() - interval '30 days')));
$$;

-- The app calls this once the nearby list is on screen. Returns the venues being read right now
-- (nearest stale ones, plus any nearby read already running) so their cards can say "Checking for events".
create or replace function request_event_reads(p_lat double precision, p_lon double precision)
returns text[]
language plpgsql security definer set search_path = public as $$
declare
  here geography := st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography;
  r_list double precision := cfg_int('event_reads_radius_mi', 10) * 1609.34;
  r_area double precision := cfg_int('event_reads_area_mi', 20) * 1609.34;
  now_max int := cfg_int('event_reads_now_max', 5);
  day_max int := cfg_int('event_reads_daily_max', null);
  area_max int := cfg_int('event_reads_area_daily_max', null);
  mkt text;
  allow_now int;
  n_high int := 0;
  n_low int := 0;
  out text[];
begin
  if auth.uid() is null or p_lat is null or p_lon is null or not flag_on('on_demand_events') then
    return '{}';
  end if;
  select v.market_id into mkt from venues v
   where v.status = 'active' and v.location is not null and v.test_owner is null
   order by v.location <-> here limit 1;

  -- Ceilings: past either one, nothing is read right away; everything waits for the group run.
  allow_now := now_max;
  if day_max is not null and (select count(*) from event_read_queue q
       where q.priority = 'high' and q.requested_at > now() - interval '1 day') >= day_max then allow_now := 0; end if;
  if area_max is not null and (select coalesce(sum(r.queued_high), 0) from event_read_requests r
       where r.market_id = mkt and r.requested_at > now() - interval '1 day') >= area_max then allow_now := 0; end if;

  with c as (
    select v.id, row_number() over (order by v.location <-> here) as rn,
           st_dwithin(v.location, here, r_list) as in_list
      from venues v
     where st_dwithin(v.location, here, r_area) and event_read_candidate(v)
  ), want as (
    select id, case when in_list and rn <= allow_now then 'high' else 'low' end as pri from c
  ), up as (
    insert into event_read_queue as q (venue_id, priority, requested_at)
    select id, pri, now() from want
    on conflict (venue_id) do update
      set priority = case when excluded.priority = 'high' then 'high' else q.priority end,
          requested_at = case when q.finished_at is not null or (excluded.priority = 'high' and q.priority = 'low')
                              then now() else q.requested_at end,
          started_at = case when q.finished_at is not null then null else q.started_at end,
          finished_at = null, found = case when q.finished_at is not null then null else q.found end,
          error = case when q.finished_at is not null then null else q.error end
      -- a row still waiting or running only ever moves up; a finished one starts over
      where q.finished_at is not null or (excluded.priority = 'high' and q.priority = 'low')
    returning q.venue_id, q.priority
  )
  select count(*) filter (where priority = 'high'), count(*) filter (where priority = 'low') into n_high, n_low from up;

  if n_high > 0 then perform event_reads_kick(false); end if;

  insert into event_read_requests (user_id, lat, lon, market_id, queued_high, queued_low)
  values (auth.uid(), round(p_lat::numeric, 2), round(p_lon::numeric, 2), mkt, n_high, n_low);

  select coalesce(array_agg(q.venue_id), '{}') into out
    from event_read_queue q join venues v on v.id = q.venue_id
   where q.priority = 'high' and q.finished_at is null
     and q.requested_at > now() - interval '15 minutes'
     and st_dwithin(v.location, here, r_list);
  return out;
end;
$$;

-- The app polls this for the venues it was told are being read.
create or replace function event_read_status(p_venue_ids text[])
returns table (venue_id text, done boolean, found int, read_at timestamptz)
language sql stable security definer set search_path = public as $$
  select v.id, q.venue_id is null or q.finished_at is not null, q.found, v.events_read_at
    from venues v left join event_read_queue q on q.venue_id = v.id
   where v.id = any(p_venue_ids[1:50]);
$$;

-- Worker (service role): take the next reads. High first; a read started 10+ minutes ago with no
-- result is taken again (the worker died), up to 3 tries.
create or replace function event_reads_claim(p_limit int default 5, p_low boolean default false)
returns table (venue_id text, priority text, name text, website text, instagram_handle text,
               market_id text, tz text, town text, needs_lookup boolean)
language sql security definer set search_path = public as $$
  with pick as (
    select q.venue_id from event_read_queue q
     where q.finished_at is null and q.attempts < 3
       and (q.started_at is null or q.started_at < now() - interval '10 minutes')
       and (q.priority = 'high' or p_low)
     order by (q.priority = 'high') desc, q.requested_at
     limit greatest(1, least(p_limit, 50))
     for update skip locked
  ), took as (
    update event_read_queue q set started_at = now(), attempts = q.attempts + 1
      from pick where q.venue_id = pick.venue_id
    returning q.venue_id, q.priority
  )
  select t.venue_id, t.priority, v.name, v.website, v.instagram_handle, v.market_id, venue_tz(v.id), v.town,
         v.instagram_handle is null
    from took t join venues v on v.id = t.venue_id;
$$;

-- Worker: report a read. p_handle saves a looked-up handle (never replaces one already there);
-- p_looked_up records a lookup attempt (found or not) for the 30-day retry; p_flag logs an
-- 'ig_guess' when the site linked several profiles. p_error marks a failed read (no events_read_at).
create or replace function event_reads_finish(p_venue text, p_found int, p_error text default null,
                                              p_handle text default null, p_looked_up boolean default false,
                                              p_flag text default null)
returns void
language plpgsql security definer set search_path = public as $$
begin
  update event_read_queue set finished_at = now(), found = p_found, error = left(p_error, 500)
   where venue_id = p_venue;
  update venues set
    instagram_handle = coalesce(instagram_handle, nullif(lower(trim(p_handle)), '')),
    ig_lookup_at = case when p_looked_up then now() else ig_lookup_at end,
    events_read_at = case when p_error is null then now() else events_read_at end
   where id = p_venue;
  if p_flag is not null then
    insert into venue_site_flags (venue_id, kind, detail) values (p_venue, 'ig_guess', left(p_flag, 1000));
  end if;
end;
$$;


-- Worker: events found earlier whose post is still up count as refreshed (so the 14-day hide
-- leaves them alone). Returns how many upcoming events the venue has now.
create or replace function event_reads_refresh(p_venue text, p_permalinks text[]) returns int
language plpgsql security definer set search_path = public as $$
begin
  update events set updated_at = now(), gone_at = null
   where venue_id = p_venue and source_url = any(p_permalinks) and event_date >= venue_local_date(p_venue);
  return (select count(*)::int from events where venue_id = p_venue and gone_at is null
            and event_date >= venue_local_date(p_venue));
end;
$$;

-- Wakes the reader: right away for reads people are waiting on, every 10 minutes for the rest.
create or replace function event_reads_kick(p_low boolean default false) returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  perform net.http_post(
    url := 'https://dxdeqsoixtrbxyyhefdg.supabase.co/functions/v1/event-reader' || case when p_low then '?low=1' else '' end,
    headers := '{"Content-Type": "application/json"}'::jsonb, body := '{}'::jsonb, timeout_milliseconds := 300000);
end $$;

create or replace function event_reads_tick() returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  -- a read whose worker died three times is closed as failed, so a later app open can queue it again
  update event_read_queue set finished_at = now(), error = coalesce(error, 'gave up after 3 tries')
   where finished_at is null and attempts >= 3 and started_at < now() - interval '10 minutes';
  if exists (select 1 from event_read_queue where finished_at is null and priority = 'high' and attempts < 3
               and (started_at is null or started_at < now() - interval '10 minutes')) then
    perform event_reads_kick(false);
  end if;
  if extract(minute from now())::int % 10 = 3
     and exists (select 1 from event_read_queue where finished_at is null and priority = 'low' and attempts < 3
                   and (started_at is null or started_at < now() - interval '10 minutes')) then
    perform event_reads_kick(true);
  end if;
end $$;

-- Hourly: hide on-demand events nobody has refreshed in 14 days (a read that finds them again
-- writes them back with gone_at null, as the nightly loader does).
create or replace function hide_stale_events() returns int
language sql security definer set search_path = public as $$
  with u as (
    update events e set gone_at = now()
      from markets m
     where m.id = e.market_id and m.refresh_tier = 'on_demand'
       and e.gone_at is null and e.event_date >= current_date - 1
       and e.updated_at < now() - make_interval(days => cfg_int('event_stale_days', 14))
    returning 1)
  select count(*)::int from u;
$$;

-- Nightly: earned tier. A market earns the nightly run with 3+ app opens in the last 7 days
-- (an open = a person's nearby list in that market on a day, so one person refreshing counts once),
-- and drops back after 2 weeks in a row under 3. Pinned markets never move.
create or replace function market_tiers_recount() returns jsonb
language plpgsql security definer set search_path = public as $$
declare up text[]; down text[];
begin
  with opens as (
    select r.market_id,
           count(distinct (r.user_id, (r.requested_at at time zone 'UTC')::date))
             filter (where r.requested_at > now() - interval '7 days') as wk1,
           count(distinct (r.user_id, (r.requested_at at time zone 'UTC')::date))
             filter (where r.requested_at <= now() - interval '7 days') as wk2
      from event_read_requests r
     where r.requested_at > now() - interval '14 days' and r.market_id is not null
     group by r.market_id
  ), p as (
    update markets m set refresh_tier = 'earned', tier_changed_at = now()
      from opens o where o.market_id = m.id and m.refresh_tier = 'on_demand' and o.wk1 >= 3
    returning m.id
  ) select coalesce(array_agg(id), '{}') into up from p;
  with opens as (
    select r.market_id,
           count(distinct (r.user_id, (r.requested_at at time zone 'UTC')::date))
             filter (where r.requested_at > now() - interval '7 days') as wk1,
           count(distinct (r.user_id, (r.requested_at at time zone 'UTC')::date))
             filter (where r.requested_at <= now() - interval '7 days') as wk2
      from event_read_requests r
     where r.requested_at > now() - interval '14 days'
     group by r.market_id
  ), d as (
    update markets m set refresh_tier = 'on_demand', tier_changed_at = now()
     where m.refresh_tier = 'earned' and coalesce(m.tier_changed_at, '-infinity') < now() - interval '14 days'
       and not exists (select 1 from opens o where o.market_id = m.id and (o.wk1 >= 3 or o.wk2 >= 3))
    returning m.id
  ) select coalesce(array_agg(id), '{}') into down from d;
  return jsonb_build_object('earned', up, 'dropped', down);
end;
$$;

-- What the nightly runner reads instead of its hardcoded list.
create or replace function nightly_markets() returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(id order by id), '{}') from markets where refresh_tier in ('pinned', 'earned');
$$;

revoke execute on function event_reads_claim(int, boolean), event_reads_finish(text, int, text, text, boolean, text),
  event_reads_refresh(text, text[]), event_reads_kick(boolean), event_reads_tick(),
  hide_stale_events(), market_tiers_recount(), nightly_markets(), event_read_candidate(venues), cfg_int(text, int)
  from public, anon, authenticated;
grant execute on function event_reads_claim(int, boolean), event_reads_finish(text, int, text, text, boolean, text),
  event_reads_refresh(text, text[]),
  hide_stale_events(), market_tiers_recount(), nightly_markets() to service_role;
revoke execute on function request_event_reads(double precision, double precision), event_read_status(text[]) from public, anon;
grant execute on function request_event_reads(double precision, double precision), event_read_status(text[]) to authenticated;

select cron.unschedule('hide-stale-events') where exists (select 1 from cron.job where jobname = 'hide-stale-events');
select cron.unschedule('event-reads') where exists (select 1 from cron.job where jobname = 'event-reads');
select cron.unschedule('market-tiers') where exists (select 1 from cron.job where jobname = 'market-tiers');
select cron.schedule('hide-stale-events', '41 * * * *', 'select public.hide_stale_events()');
select cron.schedule('market-tiers', '17 9 * * *', 'select public.market_tiers_recount()');   -- 4:17 a.m. Eastern
select cron.schedule('event-reads', '* * * * *', 'select public.event_reads_tick()');
