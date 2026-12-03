-- "It's closed for good" (Aubrey, Dec 3): the first report hides the brewery right away, and an
-- email goes to support@crackem.beer with what was reported and a link to turn it back on.
--
-- Hiding is stored in venues.overrides, like Edit listing, so the nightly load can't put it back.
-- The link opens a small page (web/reopen, on Cloudflare Pages) that shows the brewery and has a
-- "Turn it back on" button. Opening the link does nothing by itself, so an email scanner that
-- follows links can't reopen anything. Each report has its own unguessable token.
--
-- Guards against one person hiding a lot: at most 3 hides per person a day (more reports still
-- email support, without hiding), and a brewery support turned back on in the last 30 days isn't
-- hidden again by one report (support gets the email to decide).

alter table venue_reports add column if not exists reopen_token uuid not null default gen_random_uuid();
alter table venue_reports add column if not exists reopened_at timestamptz;
create unique index if not exists venue_reports_reopen_token_idx on venue_reports (reopen_token);
alter table venues add column if not exists reopened_at timestamptz;

insert into app_config (key, value) values
  ('support_email', 'support@crackem.beer'),
  ('reopen_page', 'https://crackem-support.pages.dev/reopen/')
on conflict (key) do nothing;

-- Breweries hidden the old way (status only) move into overrides so the nightly load keeps them hidden.
update venues set overrides = overrides || '{"status":"reported_closed"}'
 where status = 'reported_closed' and not overrides ? 'status';

-- Same sender as email_aubrey, any recipient.
create or replace function email_to(p_to text, p_subject text, p_body text) returns void
language plpgsql security definer set search_path = public as $$
declare k text;
begin
  select decrypted_secret into k from vault.decrypted_secrets where name = 'sendgrid_api_key';
  if k is null then return; end if;
  perform net.http_post(
    url := 'https://api.sendgrid.com/v3/mail/send',
    headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Content-Type', 'application/json'),
    body := jsonb_build_object(
      'personalizations', jsonb_build_array(jsonb_build_object('to', jsonb_build_array(jsonb_build_object('email', p_to)))),
      'from', jsonb_build_object('email', 'alerts@whatscrackin.us', 'name', 'Crackem app'),
      'subject', p_subject,
      'content', jsonb_build_array(jsonb_build_object('type', 'text/plain', 'value', p_body))));
exception when others then
  raise warning 'email_to failed: %', sqlerrm;
end;
$$;
revoke execute on function email_to(text, text, text) from public, anon, authenticated;

create or replace function suggest_update(p_venue text, p_kind text, p_value text default null, p_note text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  v venues;
  rid bigint;
  top record;
  res text := 'digest';
  fit jsonb;
begin
  if uid is null then raise exception 'not signed in'; end if;
  select * into v from venues where id = p_venue;
  if not found then raise exception 'unknown venue'; end if;
  if (select count(*) from venue_reports where user_id = uid and created_at > now() - interval '1 day') >= 30 then
    return jsonb_build_object('ok', false, 'reason', 'too_many');
  end if;
  if p_kind = 'dogs' and p_value not in ('welcome', 'patio_only', 'not_allowed') then raise exception 'bad value'; end if;
  if p_kind = 'kids' and p_value !~ '^(welcome|adults_only|until ([01]?[0-9]|2[0-3]):[0-5][0-9])$' then raise exception 'bad value'; end if;
  p_note := left(nullif(trim(p_note), ''), 500);

  -- One open report per person, venue and kind: a new one replaces the old.
  delete from venue_reports where user_id = uid and venue_id = p_venue and kind = p_kind and digested_at is null;
  insert into venue_reports (user_id, venue_id, kind, value, note) values (uid, p_venue, p_kind, p_value, p_note)
  returning id into rid;

  if p_kind = 'closed' then
    -- First report hides it (support checks and can turn it back on from the email).
    if v.status = 'active'
       and (v.reopened_at is null or v.reopened_at < now() - interval '30 days')
       and (select count(*) from venue_reports where user_id = uid and kind = 'closed' and outcome = 'hidden'
              and created_at > now() - interval '1 day') < 3 then
      update venues set overrides = overrides || '{"status":"reported_closed"}', updated_at = now() where id = p_venue;
      res := 'hidden';
    end if;
  elsif p_kind = 'hours_right' then
    if v.hours is not null then
      update venues set hours_confirmed_at = now(), hours_disputed_at = null, updated_at = now() where id = p_venue;
      res := 'applied';
    end if;
  elsif p_kind = 'hours_wrong' then
    update venues set hours_disputed_at = now(), updated_at = now() where id = p_venue;
  elsif p_kind in ('dogs', 'kids') and coalesce(v.group_fit #>> array[p_kind, 'source'], '') not in ('brewery', 'crackem') then
    -- Each person's latest answer in 180 days; the leading answer needs 2 people and a lead.
    with latest as (
      select distinct on (user_id) value from venue_reports
       where venue_id = p_venue and kind = p_kind and created_at > now() - interval '180 days'
       order by user_id, created_at desc
    ), tally as (select value, count(*) c from latest group by value)
    select t.value, t.c, coalesce((select max(c) from tally o where o.value <> t.value), 0) as other
      into top from tally t order by t.c desc limit 1;
    if top.c >= 2 and top.c > top.other then
      fit := case when top.value like 'until %'
                  then jsonb_build_object('value', 'welcome', 'until', substr(top.value, 7))
                  else jsonb_build_object('value', top.value) end
             || jsonb_build_object('source', 'visitors', 'confidence', 'medium', 'confirmed_at', now());
      update venues set community_fit = community_fit || jsonb_build_object(p_kind, fit), updated_at = now()
       where id = p_venue;
      res := 'applied';
    end if;
  end if;
  update venue_reports set outcome = res where id = rid;
  return jsonb_build_object('ok', true, 'outcome', res);
end;
$$;
grant execute on function suggest_update(text, text, text, text) to authenticated;

-- Report emails: closed reports go to support with the turn-it-back-on link; the rest to Aubrey as before.
create or replace function email_venue_report() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v venues;
  what text;
  done text;
  checkins_after int;
  last_visit timestamptz;
begin
  if old.outcome is not null or new.outcome is null then return new; end if;
  select * into v from venues where id = new.venue_id;

  if new.kind = 'closed' then
    select count(*), max(confirmed_at) into checkins_after, last_visit
      from checkins where venue_id = v.id and status = 'confirmed' and confirmed_at > now() - interval '30 days';
    done := case
      when new.outcome = 'hidden' then
        'It''s hidden from the app now. Please check whether it''s really closed.' || chr(10) || chr(10)
        || 'If it''s still open, turn it back on here (opens a page with a button):' || chr(10)
        || (select value from app_config where key = 'reopen_page') || '?t=' || new.reopen_token || chr(10) || chr(10)
        || 'If it is closed, there''s nothing to do. It stays hidden.'
      when v.status <> 'active' then
        'It was already hidden (status ' || v.status || '). Nothing to do.'
      when v.reopened_at > now() - interval '30 days' then
        'NOT hidden: support turned it back on ' || to_char(v.reopened_at, 'Mon DD') || '. If it really has closed now, '
        || 'set it to Closed for good in Edit listing in the app.'
      else
        'NOT hidden: this person has already hidden 3 breweries today. If it really is closed, '
        || 'set it to Closed for good in Edit listing in the app.' end;
    perform email_to(coalesce((select value from app_config where key = 'support_email'), 'support@crackem.beer'),
      'Crackem: reported closed: ' || v.name || ' (' || coalesce(v.town, v.market_id) || ')',
      'A Crackem user says ' || v.name || ' is closed for good.' || chr(10) || chr(10)
      || coalesce('What they wrote: "' || new.note || '"' || chr(10) || chr(10), '')
      || done || chr(10) || chr(10)
      || 'Brewery: ' || v.name || coalesce(', ' || coalesce(v.address, v.town), '') || chr(10)
      || coalesce('Website: ' || v.website || chr(10), '')
      || coalesce('Instagram: https://instagram.com/' || ltrim(v.instagram_handle, '@') || chr(10), '')
      || 'Check-ins in the last 30 days: ' || checkins_after
      || coalesce(' (last ' || to_char(last_visit at time zone 'America/New_York', 'Mon DD') || ')', '') || chr(10)
      || 'Reported ' || to_char(new.created_at at time zone 'America/New_York', 'Mon DD, HH12:MI AM') || ' ET. Id ' || v.id || ', ' || v.market_id);
    return new;
  end if;

  what := case new.kind
    when 'hours_wrong' then 'says the hours are wrong'
    when 'hours_right' then 'confirmed the hours'
    when 'dogs' then 'says dogs: ' || replace(new.value, '_', ' ')
    when 'kids' then 'says kids: ' || case new.value when 'adults_only' then '21+ only' else new.value end
    when 'location_wrong' then 'says the address or pin is wrong'
    else 'sent a note' end;
  done := case new.outcome
    when 'applied' then 'DONE AUTOMATICALLY: it shows in the app now. Nothing to do unless it looks wrong.'
    else 'NEEDS YOU: if it''s right, open ' || v.name || ' in the Crackem app and tap Edit listing (only you see that button).' end;
  perform email_aubrey(
    'Crackem update: ' || v.name || ' (' || coalesce(v.town, v.market_id) || ')',
    'A Crackem user ' || what || ' at ' || v.name || '.' || chr(10) || chr(10)
    || coalesce('What they wrote: "' || new.note || '"' || chr(10) || chr(10), '')
    || done || chr(10) || chr(10)
    || 'Venue: ' || v.name || ', ' || coalesce(v.address, v.town, '') || ' (id ' || v.id || ', ' || v.market_id || ')' || chr(10)
    || 'Hours source: ' || coalesce(v.hours_source, 'none') || coalesce(', website ' || v.website, '') || chr(10)
    || 'Database editor: https://supabase.com/dashboard/project/dxdeqsoixtrbxyyhefdg/editor');
  return new;
end;
$$;

-- The reopen page: what the link is about (no change).
create or replace function reopen_info(p_token uuid)
returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('name', v.name, 'town', coalesce(v.town, v.address), 'note', r.note,
                            'reported_at', r.created_at, 'hidden', v.status = 'reported_closed',
                            'status', v.status, 'reopened_at', r.reopened_at)
    from venue_reports r join venues v on v.id = r.venue_id
   where r.reopen_token = p_token and r.kind = 'closed' and r.created_at > now() - interval '180 days';
$$;
grant execute on function reopen_info(uuid) to anon, authenticated;

-- The button: turns it back on if it's hidden because of a closed report.
create or replace function reopen_venue(p_token uuid)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  r venue_reports;
  v venues;
begin
  select * into r from venue_reports where reopen_token = p_token and kind = 'closed'
     and created_at > now() - interval '180 days';
  if not found then return jsonb_build_object('ok', false, 'reason', 'unknown'); end if;
  select * into v from venues where id = r.venue_id;
  if v.status <> 'reported_closed' then
    return jsonb_build_object('ok', v.status = 'active', 'reason', 'not_hidden', 'status', v.status, 'name', v.name);
  end if;
  update venues set overrides = overrides - 'status', status = 'active', reopened_at = now(), updated_at = now()
   where id = v.id;
  update venue_reports set reopened_at = now(), digested_at = coalesce(digested_at, now())
   where venue_id = v.id and kind = 'closed' and reopened_at is null;
  return jsonb_build_object('ok', true, 'name', v.name);
end;
$$;
grant execute on function reopen_venue(uuid) to anon, authenticated;
