-- Test breweries keep their own time zone (venues.tz, PR #87). Every place that read the market's
-- time zone for a venue now reads the venue's first (Aubrey saw 'Open till 5' for hours 3-10 in UTC).

create or replace function venue_status(p_venue text, p_now timestamptz default now())
returns table (open_now boolean, closes_at timestamptz)
language sql stable as $$
  select s.open_now, s.closes_at
  from venues v join markets m on m.id = v.market_id
  cross join lateral venue_open_status(v.hours, coalesce(v.tz, nullif(m.tz, 'UTC'), 'America/New_York'), p_now) s
  where v.id = p_venue;
$$;


create or replace function map_venues(p_lat double precision, p_lon double precision, p_radius_mi double precision default 15)
returns table (venue_id text, name text, town text, lat double precision, lon double precision,
               miles double precision, open_now boolean, closes_at timestamptz)
language sql stable security definer set search_path = public as $$
  with here as (select st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography g)
  select v.id, v.name, v.town, st_y(v.location::geometry), st_x(v.location::geometry),
         st_distance(v.location, here.g) / 1609.34, s.open_now, s.closes_at
  from venues v
  cross join here
  join markets m on m.id = v.market_id
  cross join lateral venue_open_status(v.hours, coalesce(v.tz, nullif(m.tz, 'UTC'), 'America/New_York'), now()) s
  where v.status = 'active' and (v.test_owner is null or sees_test_venue(v.test_owner)) and v.location is not null
    and st_dwithin(v.location, here.g, least(p_radius_mi, 100) * 1609.34)
  order by v.location <-> here.g
  limit 300;
$$;


create or replace function venue_local_date(p_venue text, p_at timestamptz default now()) returns date
language sql stable security definer set search_path = public as $$
  select (p_at at time zone coalesce(v.tz, nullif(m.tz, 'UTC'), 'America/New_York'))::date
    from venues v join markets m on m.id = v.market_id where v.id = p_venue;
$$;


create or replace function checked_in_today(p_user uuid, p_venue text, p_at timestamptz default now())
returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from checkins c, venues v join markets m on m.id = v.market_id
     where v.id = p_venue and c.user_id = p_user and c.venue_id = p_venue and c.status = 'confirmed'
       and (c.confirmed_at at time zone coalesce(v.tz, nullif(m.tz, 'UTC'), 'America/New_York'))::date
         = (p_at at time zone coalesce(v.tz, nullif(m.tz, 'UTC'), 'America/New_York'))::date);
$$;


create or replace function checkin_off_hours(p_days int default 90)
returns table (checkin_id bigint, user_id uuid, venue_id text, at timestamptz)
language sql stable security definer set search_path = public as $$
  select c.id, c.user_id, c.venue_id, coalesce(c.dwell_from, c.created_at)
    from checkins c
    join venues v on v.id = c.venue_id
    left join markets m on m.id = v.market_id
   where c.source = 'app'
     and coalesce(c.dwell_from, c.created_at) > now() - make_interval(days => greatest(1, least(p_days, 365)))
     and v.hours is not null and v.hours <> '{}'::jsonb and v.hours_source is not null
     and (venue_open_status(v.hours, coalesce(v.tz, nullif(m.tz, 'UTC'), 'America/New_York'), coalesce(c.dwell_from, c.created_at))).open_now = false;
$$;


create or replace function admin_offhours_checkins(p_days int default 90)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare res jsonb;
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  with o as (select * from checkin_off_hours(p_days)),
  pairs as (
    select o.user_id, o.venue_id, count(*) as n, max(o.at) as last_at,
           (array_agg(o.at order by o.at desc))[1:5] as recent
      from o group by o.user_id, o.venue_id having count(*) > 2
  ),
  venues_ as (
    select o.venue_id, count(distinct o.user_id) as people, count(*) as n, max(o.at) as last_at
      from o group by o.venue_id having count(distinct o.user_id) >= 3
  )
  select jsonb_build_object(
    'days', p_days,
    'flags', coalesce((select jsonb_agg(jsonb_build_object(
        'user_id', p.user_id,
        'who', coalesce(nullif(pr.trivia_name, ''), nullif(pr.display_name, ''), u.email, left(p.user_id::text, 8)),
        'venue_id', p.venue_id, 'venue', v.name, 'tz', coalesce(v.tz, nullif(m.tz, 'UTC'), 'America/New_York'),
        'count', p.n, 'last_at', p.last_at, 'recent', to_jsonb(p.recent),
        'others_here', (select count(distinct o2.user_id) - 1 from o o2 where o2.venue_id = p.venue_id))
        order by p.n desc, p.last_at desc)
      from pairs p join venues v on v.id = p.venue_id left join markets m on m.id = v.market_id
      left join profiles pr on pr.id = p.user_id left join auth.users u on u.id = p.user_id), '[]'::jsonb),
    'venues', coalesce((select jsonb_agg(jsonb_build_object('venue_id', x.venue_id, 'venue', v.name,
        'people', x.people, 'count', x.n, 'last_at', x.last_at) order by x.people desc)
      from venues_ x join venues v on v.id = x.venue_id), '[]'::jsonb),
    'total', (select count(*) from o))
  into res;
  return res;
end;
$$;


create or replace function email_checkin() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v venues;
  tz text;
  who text;
  email text;
  visits int;
  people_today int;
  off boolean;
  at timestamptz;
begin
  if new.status <> 'confirmed' or new.source <> 'app' then return new; end if;
  if tg_op = 'UPDATE' and old.status = 'confirmed' then return new; end if;
  if coalesce((select value from app_config where key = 'checkin_emails'), 'on') = 'off' then return new; end if;
  select * into v from venues where id = new.venue_id;
  select coalesce(v.tz, nullif(m.tz, 'UTC'), 'America/New_York') into tz from markets m where m.id = v.market_id;
  tz := coalesce(tz, 'America/New_York');
  at := coalesce(new.dwell_from, new.created_at);
  select u.email into email from auth.users u where u.id = new.user_id;
  who := coalesce((select nullif(trim(coalesce(p.trivia_name, p.display_name, '')), '') from profiles p where p.id = new.user_id),
                  email, 'A Crackem user');
  select count(*) into visits from checkins where user_id = new.user_id and venue_id = new.venue_id and status = 'confirmed';
  select count(distinct user_id) into people_today from checkins
   where venue_id = new.venue_id and status = 'confirmed'
     and (coalesce(confirmed_at, created_at) at time zone tz)::date = (now() at time zone tz)::date;
  off := v.hours_source is not null and (venue_open_status(v.hours, tz, at)).open_now = false;
  perform email_aubrey(
    'Check-in: ' || who || ' at ' || v.name,
    who || ' checked in at ' || v.name || coalesce(' (' || v.town || ')', '') || ' at '
      || to_char(coalesce(new.confirmed_at, now()) at time zone tz, 'FMHH12:MI AM') || '.' || chr(10) || chr(10)
    || case when visits = 1 then 'First visit here.' else 'Visit #' || visits || ' here.' end || chr(10)
    || people_today || case when people_today = 1 then ' person' else ' people' end || ' checked in here today.' || chr(10)
    || 'How: ' || case coalesce(new.method, 'tap') when 'auto' then 'automatic (stayed 15 min)' when 'departure' then 'automatic (on leaving)' else 'tapped Check in' end || chr(10)
    || case when off then 'Note: the listed hours say it was closed then.' || chr(10) else '' end
    || coalesce('Account: ' || email || chr(10), '')
    || chr(10) || 'Turn these emails off: in Supabase SQL run  update app_config set value = ''off'' where key = ''checkin_emails'';');
  return new;
exception when others then
  raise warning 'email_checkin failed: %', sqlerrm;   -- never blocks a check-in
  return new;
end;
$$;


create or replace function home_places(p_lat double precision, p_lon double precision,
                                       p_radius_mi double precision default 10,
                                       p_kids boolean default false, p_dog boolean default false,
                                       p_now timestamptz default now(), p_limit int default 30)
returns table (venue_id text, name text, tier venue_tier, town text, miles double precision,
               open_now boolean, closes_at timestamptz, opens_at timestamptz, hours_source text,
               fits boolean, group_fit jsonb,
               food_title text, food_starts_at timestamptz, food_ends_at timestamptz,
               event_title text, event_starts_at timestamptz, event_on_now boolean,
               last_checkin timestamptz)
language sql stable as $$
  with me as (select st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography as g),
  base as (
    select v.*, coalesce(v.tz, nullif(m.tz, 'UTC'), 'America/New_York') as ltz, st_distance(v.location, me.g) / 1609.34 as mi,
           (p_now at time zone coalesce(v.tz, nullif(m.tz, 'UTC'), 'America/New_York'))::date as today, (p_now at time zone coalesce(v.tz, nullif(m.tz, 'UTC'), 'America/New_York'))::time as now_local
    from venues v join markets m on m.id = v.market_id cross join me
    where v.status = 'active' and (v.test_owner is null or sees_test_venue(v.test_owner))
      and (st_dwithin(v.location, me.g, p_radius_mi * 1609.34)
           or (v.location is null and st_dwithin(m.center, me.g, (p_radius_mi + 30) * 1609.34)))
  ),
  scored as (
    select b.*, s.open_now as is_open, s.closes_at as close_at,
           case when s.open_now = false then venue_opens_later(b.hours, b.ltz, p_now) end as open_at,
           fits_group(b.group_fit, p_kids, p_dog, b.now_local) as fit,
           fd.title as truck, fd.starts_at as fd_start, fd.ends_at as fd_end,
           ev.title as ev_title, ev.starts_at as ev_start,
           (ev.starts_at <= p_now and coalesce(ev.ends_at, ev.starts_at + interval '2 hours') > p_now) as ev_now
    from base b
    cross join lateral venue_open_status(b.hours, b.ltz, p_now) s
    -- food tonight: a food truck or food special posted for today that hasn't ended
    left join lateral (
      select e.title, e.starts_at, e.ends_at from events e
       where e.venue_id = b.id and e.event_date = b.today and e.gone_at is null
         and e.category like 'food_truck%'
         and (e.ends_at is null or e.ends_at > p_now)
       order by e.starts_at nulls last
       limit 1) fd on true
    left join lateral (
      select e.title, e.starts_at, e.ends_at from events e
       where e.venue_id = b.id and e.event_date = b.today and e.gone_at is null
         and coalesce(e.category, '') not like 'food_truck%'
         and (e.ends_at is null or e.ends_at > p_now)
         and (e.starts_at is null or e.ends_at is not null or e.starts_at > p_now - interval '3 hours')
       order by (e.starts_at is null), e.starts_at
       limit 1) ev on true
  )
  select id, name, tier, town, mi, is_open, close_at, open_at, hours_source, fit, group_fit,
         truck, fd_start, fd_end, ev_title, ev_start, coalesce(ev_now, false),
         (select max(c.confirmed_at) from checkins c
           where c.user_id = auth.uid() and c.venue_id = scored.id and c.status = 'confirmed')
  from scored
  where fit is distinct from false
  order by (mi is null), mi
  limit p_limit;
$$;
