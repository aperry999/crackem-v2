-- Read one brewery's events when someone opens its page (Aubrey, Dec 27 2026).
-- Same rules as the nearby-list reads (request_event_reads): only behind the on_demand_events
-- switch, only breweries event_read_candidate() allows (on-demand markets, not read in the last
-- 24 h, something to read), and nothing once the daily ceiling is reached. Not logged in
-- event_read_requests, so opening pages doesn't count toward a market earning the nightly run.
-- Returns true while a read for this brewery is running, so the page can say so.
create or replace function request_venue_read(p_venue text) returns boolean
language plpgsql volatile security definer set search_path = public as $$
declare
  v venues;
  day_max int := cfg_int('event_reads_daily_max', null);
begin
  if auth.uid() is null or p_venue is null or not flag_on('on_demand_events') then return false; end if;
  if exists (select 1 from event_read_queue q where q.venue_id = p_venue and q.priority = 'high'
               and q.finished_at is null and q.requested_at > now() - interval '15 minutes') then
    return true;
  end if;
  select * into v from venues where id = p_venue;
  if not found or not event_read_candidate(v) then return false; end if;
  if day_max is not null and (select count(*) from event_read_queue q
       where q.priority = 'high' and q.requested_at > now() - interval '1 day') >= day_max then
    return false;
  end if;
  insert into event_read_queue as q (venue_id, priority, requested_at)
  values (p_venue, 'high', now())
  on conflict (venue_id) do update
    set priority = 'high', requested_at = now(),
        started_at = case when q.finished_at is not null then null else q.started_at end,
        finished_at = null,
        found = case when q.finished_at is not null then null else q.found end,
        error = case when q.finished_at is not null then null else q.error end;
  perform event_reads_kick(false);
  return true;
end;
$$;
revoke execute on function request_venue_read(text) from public, anon;
grant execute on function request_venue_read(text) to authenticated;
