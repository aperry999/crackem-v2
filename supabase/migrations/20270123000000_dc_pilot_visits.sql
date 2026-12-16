-- Liebation pilot page funnel (Aubrey, Dec 16): how many people land on crackem.us/liebation/pilot
-- (the QR code adds ?src=tollroad), how many start the form, how many sign up.
-- * The page reports a 'visit' on load and a 'form_start' the first time someone types or taps a
--   field. Each phone gets a random visitor id kept on that phone; no name, email or location.
-- * Every new signup emails Aubrey right away.
-- * A summary of the day goes to Aubrey at 9:03 p.m. Eastern (only on days with any activity).
-- * The admin page shows the same numbers (dc_pilot_admin_list / dc_pilot_admin gain 'funnel').

create table if not exists dc_pilot_events (
  id         bigint generated always as identity primary key,
  visitor_id text not null,
  event      text not null check (event in ('visit', 'form_start')),
  source     text not null default 'direct',
  ip_hash    text,
  created_at timestamptz not null default now()
);
create index if not exists dc_pilot_events_at on dc_pilot_events (created_at);
create index if not exists dc_pilot_events_visitor on dc_pilot_events (visitor_id, event, created_at);
alter table dc_pilot_events enable row level security;
revoke all on dc_pilot_events from anon, authenticated;

-- Called by the page. Ignores repeats from the same phone within 30 minutes and caps any one IP
-- at 300 events an hour, so a reloaded page or a script can't inflate the counts much.
create or replace function dc_pilot_track(p_visitor text, p_event text, p_source text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  vid text := left(regexp_replace(coalesce(p_visitor, ''), '[^A-Za-z0-9_-]', '', 'g'), 64);
  ev  text := lower(coalesce(p_event, ''));
  src text := coalesce(nullif(left(regexp_replace(lower(trim(coalesce(p_source, ''))), '[^a-z0-9_-]', '', 'g'), 40), ''), 'direct');
  ip  text := md5('dc_pilot/' || dc_request_ip());
begin
  if length(vid) < 8 or ev not in ('visit', 'form_start') then return jsonb_build_object('ok', false); end if;
  if exists (select 1 from dc_pilot_events where visitor_id = vid and event = ev
                and created_at > now() - interval '30 minutes') then
    return jsonb_build_object('ok', true);
  end if;
  if (select count(*) from dc_pilot_events where ip_hash = ip and created_at > now() - interval '1 hour') >= 300 then
    return jsonb_build_object('ok', true);
  end if;
  insert into dc_pilot_events (visitor_id, event, source, ip_hash) values (vid, ev, src, ip);
  return jsonb_build_object('ok', true);
end;
$$;
revoke execute on function dc_pilot_track(text, text, text) from public;
grant execute on function dc_pilot_track(text, text, text) to anon, authenticated;

-- Unique visitors, form starters and signups per source since p_since.
create or replace function dc_pilot_funnel(p_since timestamptz) returns jsonb
language sql stable security definer set search_path = public as $$
  with v as (select source, count(distinct visitor_id) n from dc_pilot_events
              where event = 'visit' and created_at >= p_since group by 1),
       f as (select source, count(distinct visitor_id) n from dc_pilot_events
              where event = 'form_start' and created_at >= p_since group by 1),
       s as (select source, count(*) n from dc_pilot_signups where created_at >= p_since group by 1),
       src as (select source from v union select source from f union select source from s)
  select coalesce(jsonb_agg(jsonb_build_object(
           'source', src.source,
           'visitors', coalesce(v.n, 0), 'form_starts', coalesce(f.n, 0), 'signups', coalesce(s.n, 0))
         order by coalesce(v.n, 0) desc, src.source), '[]')
    from src left join v using (source) left join f using (source) left join s using (source);
$$;
revoke execute on function dc_pilot_funnel(timestamptz) from public, anon, authenticated;

-- Start of today, Eastern time.
create or replace function dc_today_eastern() returns timestamptz
language sql stable set search_path = public as $$
  select date_trunc('day', now() at time zone 'America/New_York') at time zone 'America/New_York';
$$;

-- Instant email for each new signup.
create or replace function dc_pilot_signup_alert() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  total int;
  today jsonb;
begin
  select count(*) into total from dc_pilot_signups;
  today := dc_pilot_funnel(dc_today_eastern());
  perform email_aubrey(
    'Liebation signup: ' || new.first_name || ' ' || left(new.last_name, 1) || '. (' || new.source || ')',
    new.first_name || ' ' || new.last_name || ' signed up for Liebation.' || E'\n'
    || 'Phone: ' || case new.phone_type when 'ios' then 'iPhone' else 'Android' end || E'\n'
    || 'Source: ' || new.source || E'\n'
    || 'Signups so far: ' || total || E'\n\n'
    || E'Today by source (visitors / started form / signed up):\n'
    || coalesce((select string_agg('  ' || (x->>'source') || ': ' || (x->>'visitors') || ' / '
                                   || (x->>'form_starts') || ' / ' || (x->>'signups'), E'\n')
                   from jsonb_array_elements(today) x), '  none')
    || E'\n\nFull list: https://crackem.us/liebation/admin');
  return new;
end;
$$;
drop trigger if exists dc_pilot_signup_alert on dc_pilot_signups;
create trigger dc_pilot_signup_alert after insert on dc_pilot_signups
  for each row execute function dc_pilot_signup_alert();

create or replace function dc_count(n bigint, one text, many text) returns text
language sql immutable as $$ select n || ' ' || case when n = 1 then one else many end $$;

create or replace function dc_pilot_funnel_text(p jsonb) returns text
language sql immutable as $$
  select string_agg('  ' || (x->>'source') || ': ' || dc_count((x->>'visitors')::bigint, 'visitor', 'visitors')
                    || ', ' || (x->>'form_starts') || ' started the form, ' || (x->>'signups') || ' signed up', E'\n')
    from jsonb_array_elements(p) x;
$$;

-- Evening summary of the day (Eastern). Skipped on days with no visits, form starts or signups.
create or replace function dc_pilot_daily_summary() returns void
language plpgsql security definer set search_path = public as $$
declare
  today jsonb := dc_pilot_funnel(dc_today_eastern());
  alltime jsonb := dc_pilot_funnel('-infinity');
begin
  if jsonb_array_length(today) = 0 then return; end if;
  perform email_aubrey(
    'Liebation page today: '
      || dc_count((select sum((x->>'visitors')::int) from jsonb_array_elements(today) x), 'visitor', 'visitors') || ', '
      || dc_count((select sum((x->>'signups')::int) from jsonb_array_elements(today) x), 'signup', 'signups'),
    E'Today on crackem.us/liebation/pilot:\n' || dc_pilot_funnel_text(today) || E'\n\nAll time:\n'
    || dc_pilot_funnel_text(alltime)
    || E'\n\nVisitors are counted once per phone. "Started the form" means they typed or tapped in it.'
    || E'\nFull list: https://crackem.us/liebation/admin');
end;
$$;
revoke execute on function dc_pilot_daily_summary() from public, anon, authenticated;
select cron.schedule('dc-pilot-daily-summary', '3 2 * * *', 'select public.dc_pilot_daily_summary()');  -- 9:03 p.m. Eastern (10:03 during daylight time)

-- Admin list: add the funnel (today and all time). Same rows and counts as before.
create or replace function dc_pilot_admin_data() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'total', (select count(*) from dc_pilot_signups),
    'by_phone', (select coalesce(jsonb_object_agg(phone_type, n), '{}') from
                  (select phone_type, count(*) n from dc_pilot_signups group by 1) x),
    'by_status', (select coalesce(jsonb_object_agg(status, n), '{}') from
                  (select status, count(*) n from dc_pilot_signups group by 1) x),
    'by_source', (select coalesce(jsonb_object_agg(source, n), '{}') from
                  (select source, count(*) n from dc_pilot_signups group by 1) x),
    'unsubscribed', (select count(*) from dc_pilot_signups where unsubscribed_at is not null),
    'funnel_today', dc_pilot_funnel(dc_today_eastern()),
    'funnel_all', dc_pilot_funnel('-infinity'),
    'rows', (select coalesce(jsonb_agg(jsonb_build_object(
               'created_at', created_at, 'first_name', first_name, 'last_name', last_name,
               'email', email, 'phone_type', phone_type, 'source', source, 'status', status,
               'invited_night_id', invited_night_id, 'unsubscribed_at', unsubscribed_at)
             order by created_at desc), '[]') from dc_pilot_signups));
$$;
revoke execute on function dc_pilot_admin_data() from public, anon, authenticated;

create or replace function dc_pilot_admin_list(p_session text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not exists (select 1 from dc_admin_sessions
                  where token_hash = dc_hash(p_session) and expires_at > now()) then
    raise exception 'not allowed';
  end if;
  return dc_pilot_admin_data();
end;
$$;

create or replace function dc_pilot_admin() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  return dc_pilot_admin_data();
end;
$$;
