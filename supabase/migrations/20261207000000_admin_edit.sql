-- Edit listing (Aubrey, Dec 2): Crackem staff fix a brewery from its page in the app.
-- Edits are stored as overrides, so the nightly load (registry sheet, website hours,
-- Instagram extraction) never undoes them:
--   name, address, town, website, instagram, status, pin -> venues.overrides, applied by trigger
--   hours                                               -> hours_source 'crackem' (nightly skips)
--   food, drinks, seating, dogs, kids                   -> venues.community_fit, source 'crackem'

create table if not exists admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  added_at timestamptz not null default now()
);
alter table admins enable row level security;
insert into admins (user_id) select id from auth.users where lower(email) = 'aperry@crackem.beer'
on conflict do nothing;

create or replace function is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from admins where user_id = auth.uid());
$$;
grant execute on function is_admin() to authenticated;

alter table venues drop constraint if exists venues_hours_source_check;
alter table venues add constraint venues_hours_source_check
  check (hours_source in ('website', 'instagram', 'brewery', 'crackem'));
alter table venues add column if not exists overrides jsonb not null default '{}'::jsonb;

create or replace function apply_venue_overrides() returns trigger
language plpgsql as $$
declare o jsonb := coalesce(new.overrides, '{}'::jsonb);
begin
  if o ? 'name' then new.name := o->>'name'; end if;
  if o ? 'address' then new.address := nullif(o->>'address', ''); end if;
  if o ? 'town' then new.town := nullif(o->>'town', ''); end if;
  if o ? 'website' then new.website := nullif(o->>'website', ''); end if;
  if o ? 'instagram_handle' then new.instagram_handle := nullif(o->>'instagram_handle', ''); end if;
  if o ? 'status' then new.status := o->>'status'; end if;
  if o ? 'lat' and o ? 'lon' then
    new.location := st_setsrid(st_makepoint((o->>'lon')::float8, (o->>'lat')::float8), 4326)::geography;
  end if;
  return new;
end;
$$;
drop trigger if exists venues_apply_overrides on venues;
create trigger venues_apply_overrides before insert or update on venues
  for each row execute function apply_venue_overrides();

-- p_edit: any of
--   name, address, town, website, instagram_handle  (text; '' clears)
--   status: 'active' | 'closed'
--   lat, lon
--   hours: {"mon": [["15:00","23:00"]], ...} or null to clear (back to website/Instagram)
--   fit: {"dogs": "welcome", "kids": "until 19:00", "kitchen": "yes", "food_trucks": "regular", ...}
--        a value of "unknown" removes Crackem's answer for that item
create or replace function admin_update_venue(p_venue text, p_edit jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  ov jsonb := '{}'::jsonb;
  k text;
  val text;
  cf jsonb;
  gone text[] := '{}';
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if not exists (select 1 from venues where id = p_venue) then raise exception 'unknown venue'; end if;

  foreach k in array array['name', 'address', 'town', 'website', 'instagram_handle', 'status', 'lat', 'lon'] loop
    if p_edit ? k then ov := ov || jsonb_build_object(k, p_edit->k); end if;
  end loop;
  if ov ? 'status' and ov->>'status' not in ('active', 'closed') then raise exception 'bad status'; end if;
  if ov ? 'name' and length(trim(ov->>'name')) < 2 then raise exception 'name too short'; end if;
  if ov <> '{}'::jsonb then
    update venues set overrides = overrides || ov, updated_at = now() where id = p_venue;
  end if;

  if p_edit ? 'hours' then
    if jsonb_typeof(p_edit->'hours') = 'object' then
      update venues set hours = p_edit->'hours', hours_source = 'crackem',
                        hours_confirmed_at = now(), hours_disputed_at = null, updated_at = now()
       where id = p_venue;
    else  -- cleared: the nightly website/Instagram read takes over again
      update venues set hours = null, hours_source = null, updated_at = now() where id = p_venue;
    end if;
  end if;

  if p_edit ? 'fit' then
    select community_fit into cf from venues where id = p_venue;
    for k, val in select key, value #>> '{}' from jsonb_each(p_edit->'fit') loop
      if k not in ('kids', 'dogs', 'kitchen', 'food_trucks', 'cocktails', 'wine', 'cider', 'seltzer',
                   'na_beer', 'mocktails', 'low_abv', 'outdoor_seating', 'covered_outdoor', 'indoor_ac') then
        raise exception 'unknown item %', k;
      end if;
      if val = 'unknown' or val is null then
        cf := cf - k;
        gone := gone || k;
      else
        cf := cf || jsonb_build_object(k,
          case when k = 'kids' and val like 'until %'
               then jsonb_build_object('value', 'welcome', 'until', substr(val, 7))
               else jsonb_build_object('value', val) end
          || jsonb_build_object('source', 'crackem', 'confidence', 'high', 'confirmed_at', now()));
      end if;
    end loop;
    -- One update, so the merge trigger sees the new community_fit; answers removed here also
    -- leave group_fit (the Instagram extraction's own answer returns with the nightly load).
    update venues set community_fit = cf, group_fit = group_fit - gone, updated_at = now() where id = p_venue;
  end if;

  -- Open suggestions about this venue count as handled.
  update venue_reports set digested_at = now() where venue_id = p_venue and digested_at is null;
  return (select to_jsonb(v) - 'location' from venues v where id = p_venue);
end;
$$;
grant execute on function admin_update_venue(text, jsonb) to authenticated;

-- Staff can open hidden breweries (closed, reported closed, city guide) to fix them.
drop policy if exists "admins read all venues" on venues;
create policy "admins read all venues" on venues for select using (is_admin());

-- Visitors' dogs/kids answers never replace what Crackem staff set (same as brewery-set).
create or replace function suggest_update(p_venue text, p_kind text, p_value text default null, p_note text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  v venues;
  rid bigint;
  n int;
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
    select count(distinct user_id) into n from venue_reports r
     where r.venue_id = p_venue and r.kind = 'closed' and r.created_at > now() - interval '60 days'
       and not exists (select 1 from checkins c where c.venue_id = p_venue and c.status = 'confirmed'
                         and c.confirmed_at > r.created_at);
    if n >= 2 and v.status = 'active' then
      update venues set status = 'reported_closed', updated_at = now() where id = p_venue;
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

-- Suggestion emails point to Edit listing instead of the database editor.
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
    when 'hidden' then 'DONE AUTOMATICALLY: 2+ people said it closed, so it is hidden from the app. If it is open, set its status back to ''active'' in the database editor (link below).'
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
