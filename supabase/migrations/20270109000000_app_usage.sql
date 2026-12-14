-- First-party app usage (Aubrey, 2026-12-14): app opens, time in app and screens viewed, so the
-- weekly KPI email can report them. No third-party analytics; data stays in our database.
create table if not exists app_sessions (
  id            uuid primary key,
  user_id       uuid references auth.users(id) on delete cascade,
  device_id     text not null,
  platform      text,
  app_version   text,
  started_at    timestamptz not null default now(),
  last_seen_at  timestamptz not null default now()
);
create index if not exists app_sessions_started on app_sessions (started_at);
create index if not exists app_sessions_user on app_sessions (user_id);
create table if not exists app_screen_views (
  session_id  uuid not null references app_sessions(id) on delete cascade,
  screen      text not null,
  viewed_at   timestamptz not null default now()
);
create index if not exists app_screen_views_at on app_screen_views (viewed_at);
alter table app_sessions enable row level security;
alter table app_screen_views enable row level security;

-- Called when the app comes to the foreground, about once a minute while it stays there, and on
-- each screen change. A session is one stretch of use; the app starts a new one after 30 minutes away.
create or replace function app_ping(p_session uuid, p_device text, p_platform text, p_version text,
                                    p_screen text default null) returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  if p_session is null or coalesce(length(p_device), 0) not between 8 and 64 then return; end if;
  insert into app_sessions (id, user_id, device_id, platform, app_version)
  values (p_session, auth.uid(), p_device, left(p_platform, 16), left(p_version, 32))
  on conflict (id) do update set last_seen_at = now(), user_id = coalesce(app_sessions.user_id, excluded.user_id)
   where app_sessions.device_id = excluded.device_id and app_sessions.started_at > now() - interval '12 hours';
  if nullif(trim(coalesce(p_screen, '')), '') is not null
     and exists (select 1 from app_sessions where id = p_session and device_id = p_device) then
    insert into app_screen_views (session_id, screen) values (p_session, left(trim(p_screen), 80));
  end if;
end $$;
revoke all on function app_ping(uuid, text, text, text, text) from public;
grant execute on function app_ping(uuid, text, text, text, text) to anon, authenticated;

-- Usage numbers for the weekly KPI email. Staff are left out by user id; signed-out devices count.
create or replace function admin_usage(p_from timestamptz, p_to timestamptz) returns jsonb
language sql stable security definer set search_path = public as $$
  with s as (
    select *, extract(epoch from (last_seen_at - started_at)) / 60.0 as mins from app_sessions
     where started_at >= p_from and started_at < p_to
       and (user_id is null or user_id not in (select user_id from admins))),
  daily as (
    select (started_at at time zone 'America/New_York')::date d, count(distinct coalesce(user_id::text, device_id)) n
      from s group by 1)
  select jsonb_build_object(
    'app_sessions', (select count(*) from s),
    'app_users', (select count(distinct coalesce(user_id::text, device_id)) from s),
    'app_signed_in_users', (select count(distinct user_id) from s),
    'app_daily_avg', (select round(coalesce(sum(n), 0) / 7.0, 1) from daily),
    'app_minutes_total', (select round(coalesce(sum(mins), 0))::int from s),
    'app_minutes_median', (select round((percentile_cont(0.5) within group (order by mins))::numeric, 1) from s),
    'app_sessions_per_user', (select round(count(*)::numeric / nullif(count(distinct coalesce(user_id::text, device_id)), 0), 1) from s),
    'app_ios', (select count(distinct device_id) from s where platform = 'ios'),
    'app_android', (select count(distinct device_id) from s where platform = 'android'),
    'top_screens', (select coalesce(jsonb_agg(jsonb_build_object('screen', screen, 'views', n, 'people', p) order by n desc), '[]') from (
                      select v.screen, count(*) n, count(distinct coalesce(s.user_id::text, s.device_id)) p
                        from app_screen_views v join s on s.id = v.session_id group by 1 order by 2 desc limit 10) x));
$$;
revoke execute on function admin_usage(timestamptz, timestamptz) from public, anon, authenticated;
