-- One email to Aubrey per check-in (Aubrey, Dec 11: wants real-time check-in updates; push needs a
-- new build, so email for now). Sent the moment a check-in counts (confirmed), through the same
-- SendGrid path as the community emails (email_aubrey). Imported check-ins are skipped.
-- Off switch: app_config checkin_emails = 'off' (staff: select admin_set_checkin_emails(false)).
insert into app_config (key, value) values ('checkin_emails', 'on') on conflict (key) do nothing;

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
  select coalesce(nullif(m.tz, 'UTC'), 'America/New_York') into tz from markets m where m.id = v.market_id;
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
drop trigger if exists checkins_email on checkins;
create trigger checkins_email after insert or update of status on checkins
  for each row when (new.status = 'confirmed') execute function email_checkin();

create or replace function admin_set_checkin_emails(p_on boolean) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  insert into app_config (key, value) values ('checkin_emails', case when p_on then 'on' else 'off' end)
    on conflict (key) do update set value = excluded.value;
  return p_on;
end $$;
revoke all on function admin_set_checkin_emails(boolean) from public, anon;
grant execute on function admin_set_checkin_emails(boolean) to authenticated;
create or replace function checkin_emails_on() returns boolean
language sql stable security definer set search_path = public as $$
  select is_admin() and coalesce((select value from app_config where key = 'checkin_emails'), 'on') <> 'off';
$$;
grant execute on function checkin_emails_on() to authenticated;
