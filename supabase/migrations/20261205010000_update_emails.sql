-- One email to Aubrey per community item (Aubrey, Dec 2: "one per item right now, may change
-- it later"). Sent from the database the moment it happens: pg_net posts to SendGrid with the
-- key kept in Supabase Vault (set by the service-key RPC set_alert_key, never in SQL text).
-- From alerts@whatscrackin.us (already verified in SendGrid) to aperry@crackem.beer.
-- To switch to the daily digest instead: drop the two triggers below and run
-- pipeline/community_digest.py --mark nightly.

create extension if not exists pg_net;

create or replace function set_alert_key(p_key text) returns void
language plpgsql security definer set search_path = public, vault as $$
begin
  if exists (select 1 from vault.secrets where name = 'sendgrid_api_key') then
    perform vault.update_secret((select id from vault.secrets where name = 'sendgrid_api_key'), p_key);
  else
    perform vault.create_secret(p_key, 'sendgrid_api_key');
  end if;
end;
$$;
revoke execute on function set_alert_key(text) from public, anon, authenticated;

create or replace function email_aubrey(p_subject text, p_body text) returns void
language plpgsql security definer set search_path = public as $$
declare k text;
begin
  select decrypted_secret into k from vault.decrypted_secrets where name = 'sendgrid_api_key';
  if k is null then return; end if;                      -- no key yet: nothing sent, nothing fails
  perform net.http_post(
    url := 'https://api.sendgrid.com/v3/mail/send',
    headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Content-Type', 'application/json'),
    body := jsonb_build_object(
      'personalizations', jsonb_build_array(jsonb_build_object('to', jsonb_build_array(jsonb_build_object('email', 'aperry@crackem.beer')))),
      'from', jsonb_build_object('email', 'alerts@whatscrackin.us', 'name', 'Crackem app'),
      'subject', p_subject,
      'content', jsonb_build_array(jsonb_build_object('type', 'text/plain', 'value', p_body))));
exception when others then
  raise warning 'email_aubrey failed: %', sqlerrm;        -- an email problem never blocks the app
end;
$$;
revoke execute on function email_aubrey(text, text) from public, anon, authenticated;

-- A report: sent once suggest_update has decided the outcome (it sets outcome right after insert).
create or replace function email_venue_report() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v venues;
  what text;
  done text;
begin
  if old.outcome is not null or new.outcome is null then return new; end if;
  select * into v from venues where id = new.venue_id;
  what := case new.kind
    when 'closed' then 'says it''s closed for good'
    when 'hours_wrong' then 'says the hours are wrong'
    when 'hours_right' then 'confirmed the hours'
    when 'dogs' then 'says dogs: ' || replace(new.value, '_', ' ')
    when 'kids' then 'says kids: ' || case new.value when 'adults_only' then '21+ only' else new.value end
    when 'location_wrong' then 'says the address or pin is wrong'
    else 'sent a note' end;
  done := case new.outcome
    when 'hidden' then 'DONE AUTOMATICALLY: 2+ people said it closed, so it is hidden from the app. If it is open, set its status back to ''active''.'
    when 'applied' then 'DONE AUTOMATICALLY: it shows in the app now. Nothing to do unless it looks wrong.'
    else 'NEEDS YOU: update the venue if it''s right.' end;
  perform email_aubrey(
    'Crackem update: ' || v.name || ' (' || coalesce(v.town, v.market_id) || ')',
    'A Crackem user ' || what || ' at ' || v.name || '.' || chr(10) || chr(10)
    || coalesce('What they wrote: "' || new.note || '"' || chr(10) || chr(10), '')
    || done || chr(10) || chr(10)
    || 'Venue: ' || v.name || ', ' || coalesce(v.address, v.town, '') || ' (id ' || v.id || ', ' || v.market_id || ')' || chr(10)
    || 'Hours source: ' || coalesce(v.hours_source, 'none') || coalesce(', website ' || v.website, '') || chr(10)
    || 'Edit it: https://supabase.com/dashboard/project/dxdeqsoixtrbxyyhefdg/editor');
  return new;
end;
$$;
drop trigger if exists venue_reports_email on venue_reports;
create trigger venue_reports_email after update of outcome on venue_reports
  for each row execute function email_venue_report();

-- A brewery someone added.
create or replace function email_venue_added() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.added_by is null then return new; end if;
  perform email_aubrey(
    'Crackem: brewery added: ' || new.name || ' (' || coalesce(new.town, new.market_id) || ')',
    'A Crackem user added ' || new.name || '. It is live in the app now so they can check in.' || chr(10) || chr(10)
    || 'Address: ' || coalesce(new.address, 'none (pinned where they stood)') || chr(10)
    || 'Map: https://www.openstreetmap.org/?mlat=' || st_y(new.location::geometry) || '&mlon=' || st_x(new.location::geometry) || '#map=18/'
    || st_y(new.location::geometry) || '/' || st_x(new.location::geometry) || chr(10)
    || 'Id ' || new.id || ', market ' || new.market_id || chr(10) || chr(10)
    || 'Tonight''s run looks for its website, hours and logo.'
    || case when new.market_id in ('orlando', 'charlotte') then ' It''s in a nightly city: add it to the registry sheet so its events are pulled.' else '' end
    || chr(10) || 'Not a real brewery? Set its status to ''removed'': https://supabase.com/dashboard/project/dxdeqsoixtrbxyyhefdg/editor');
  return new;
end;
$$;
drop trigger if exists venues_added_email on venues;
create trigger venues_added_email after insert on venues
  for each row when (new.added_by is not null) execute function email_venue_added();
