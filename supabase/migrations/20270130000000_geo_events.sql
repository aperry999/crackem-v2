-- Geofence diary (Aubrey, Dec 21). Automatic check-ins missed at Tactical (Dec 18) and for Gogo at
-- KP's (Dec 21) because the phone was silent, and the server couldn't say why: was the watch list
-- missing, out of date, or there and simply not fired? The app now keeps a small diary of what it
-- does with geofences and sends it here in batches:
--   rebuild      the watch list was rebuilt (why, how many venues, area size, re-registered or not)
--   bg_run       the periodic background task ran
--   enter / exit a geofence fired (venue id)
--   area_exit    left the big area circle
--   move         Android's "moved about 800 m" reading arrived
-- Only signed-in people with automatic check-ins on send anything. No location is stored (the
-- permission prompt promises Crackem never records where else you go): only times, venue ids
-- for geofence events, and list sizes. Rows are deleted after 30 days.

create table if not exists geo_events (
  id          bigint generated always as identity primary key,
  user_id     uuid not null,
  device_id   text,
  platform    text,
  app_version text,
  kind        text not null,
  detail      jsonb not null default '{}'::jsonb,
  happened_at timestamptz not null,
  received_at timestamptz not null default now()
);
create index if not exists geo_events_user_time on geo_events (user_id, happened_at desc);
create index if not exists geo_events_received on geo_events (received_at);
alter table geo_events enable row level security;   -- no policies: written only through geo_log

create or replace function geo_try_ts(p text) returns timestamptz
language plpgsql stable as $$
begin
  return p::timestamptz;
exception when others then
  return null;
end $$;

-- Takes up to 200 queued events: [{kind, at, detail}]. Bad entries are skipped, never an error,
-- so a broken entry can't keep the phone's queue stuck.
create or replace function geo_log(p_device text, p_platform text, p_version text, p_events jsonb)
returns int
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  n int;
begin
  if uid is null or jsonb_typeof(p_events) <> 'array' then return 0; end if;
  insert into geo_events (user_id, device_id, platform, app_version, kind, detail, happened_at)
  select uid, left(p_device, 64), left(p_platform, 16), left(p_version, 32), left(e->>'kind', 32),
         case when jsonb_typeof(e->'detail') = 'object' and length((e->'detail')::text) <= 2000
              then e->'detail' else '{}'::jsonb end,
         -- Phone clocks drift and queues can sit offline: keep the phone's time if it's sane.
         case when geo_try_ts(e->>'at') between now() - interval '7 days' and now() + interval '5 minutes'
              then geo_try_ts(e->>'at') else now() end
    from (select value e from jsonb_array_elements(p_events) limit 200) x
   where jsonb_typeof(e) = 'object' and nullif(trim(coalesce(e->>'kind', '')), '') is not null;
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function geo_log(text, text, text, jsonb) from public, anon;
grant execute on function geo_log(text, text, text, jsonb) to authenticated;

create or replace function geo_events_cleanup() returns void
language sql volatile security definer set search_path = public as $$
  delete from geo_events where received_at < now() - interval '30 days';
$$;
revoke all on function geo_events_cleanup() from public, anon, authenticated;

select cron.schedule('geo-events-cleanup', '41 8 * * *', 'select public.geo_events_cleanup()');   -- 3:41 a.m. Eastern
