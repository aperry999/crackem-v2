-- Community updates (Aubrey, Dec 2): "Suggest an update" on every venue page and "Add a brewery".
-- Low-risk fixes apply on their own when visitors agree; everything else, and every
-- added brewery, goes into one daily digest (pipeline/community_digest.py). No per-item email.
--
--   closed for good   2 different people within 60 days -> hidden (status 'reported_closed')
--   hours are right   1 person -> "Hours confirmed by a visitor <date>"
--   hours are wrong   1 person -> "A visitor says these hours may be off" + digest
--   dogs / kids       2 people agree, and more than disagree -> shown (visitor-confirmed)
--   pin, other        digest
-- Hours a brewery set itself, and dogs/kids it set itself, are never changed by visitors.

alter table venues add column if not exists added_by uuid references auth.users(id) on delete set null;
alter table venues add column if not exists created_at timestamptz not null default now();
alter table venues add column if not exists hours_confirmed_at timestamptz;
alter table venues add column if not exists hours_disputed_at timestamptz;
alter table venues add column if not exists community_fit jsonb not null default '{}'::jsonb;
alter table venues add column if not exists added_digested_at timestamptz;   -- listed in a daily digest

-- Visitor-confirmed dogs/kids win over the Instagram extraction, and survive the nightly load
-- (which rewrites group_fit from the extraction).
create or replace function merge_community_fit() returns trigger
language plpgsql as $$
begin
  new.group_fit := coalesce(new.group_fit, '{}'::jsonb) || coalesce(new.community_fit, '{}'::jsonb);
  return new;
end;
$$;
drop trigger if exists venues_merge_community_fit on venues;
create trigger venues_merge_community_fit before insert or update of group_fit, community_fit on venues
  for each row execute function merge_community_fit();

create table if not exists venue_reports (
  id          bigint generated always as identity primary key,
  user_id     uuid references auth.users(id) on delete set null,
  venue_id    text not null references venues(id) on delete cascade,
  kind        text not null check (kind in ('closed', 'hours_wrong', 'hours_right', 'dogs', 'kids', 'location_wrong', 'other')),
  value       text,                 -- dogs: welcome|patio_only|not_allowed; kids: welcome|adults_only|until HH:MM
  note        text,                 -- what they typed (correct hours, what's wrong)
  outcome     text,                 -- applied | hidden | digest
  created_at  timestamptz not null default now(),
  digested_at timestamptz
);
create index if not exists venue_reports_venue_idx on venue_reports (venue_id, kind, created_at desc);
alter table venue_reports enable row level security;
drop policy if exists "own venue reports" on venue_reports;
create policy "own venue reports" on venue_reports for select using (user_id = auth.uid());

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
  elsif p_kind in ('dogs', 'kids') and coalesce(v.group_fit #>> array[p_kind, 'source'], '') <> 'brewery' then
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

-- Search for "Add a brewery": what we already have, nearest first.
create or replace function find_venues(p_q text, p_lat double precision default null, p_lon double precision default null)
returns table (id text, name text, town text, address text, miles double precision)
language sql stable security definer set search_path = public as $$
  select v.id, v.name, v.town, v.address,
         case when p_lat is null or v.location is null then null
              else st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) / 1609.34 end
  from venues v
  where v.status = 'active' and length(trim(p_q)) >= 2
    and v.name ilike '%' || replace(replace(trim(p_q), '%', ''), '_', '') || '%'
    and (p_lat is null or v.location is null
         or st_dwithin(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography, 100 * 1609.34))
  order by 5 nulls last, 2
  limit 8;
$$;
grant execute on function find_venues(text, double precision, double precision) to anon, authenticated;

-- Add a brewery. Live right away so the person can check in; the nightly run builds its page
-- (website, hours, logo) and the daily digest lists it. Returns the existing venue instead when
-- one is already within 60 m, or within 300 m with a matching name.
create or replace function add_venue(p_name text, p_lat double precision, p_lon double precision,
                                     p_address text default null, p_town text default null,
                                     p_website text default null, p_osm text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  here geography := st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography;
  nm text := left(trim(p_name), 80);
  ex venues;
  mkt text;
  vid text;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if length(nm) < 2 or p_lat is null or p_lon is null then raise exception 'name and location needed'; end if;
  if (select count(*) from venues where added_by = uid and created_at > now() - interval '1 day') >= 3 then
    return jsonb_build_object('ok', false, 'reason', 'too_many');
  end if;
  select * into ex from venues v
   where v.status in ('active', 'city_guide') and v.location is not null
     and (st_dwithin(v.location, here, 60)
          or (st_dwithin(v.location, here, 300)
              and lower(split_part(v.name, ' ', 1)) = lower(split_part(nm, ' ', 1))))
   order by st_distance(v.location, here) limit 1;
  if found then
    -- A brewery we had but kept off the list (inside a city guide): someone wants it, show it.
    if ex.status = 'city_guide' then
      update venues set status = 'active', added_by = coalesce(added_by, uid), updated_at = now() where id = ex.id;
    end if;
    return jsonb_build_object('ok', true, 'venue_id', ex.id, 'existing', true, 'name', ex.name);
  end if;

  select m.id into mkt from markets m
   where m.center is not null and st_dwithin(m.center, here, 60 * 1609.34)
   order by st_distance(m.center, here) limit 1;
  if mkt is null then
    if p_lat between 18 and 23 and p_lon between -161 and -154 then mkt := 'us-hawaii';
    elsif p_lat between 51 and 72 and p_lon < -129 then mkt := 'us-alaska';
    elsif p_lat between 24 and 50 and p_lon between -125 and -66 then
      mkt := case when p_lon > -87 then 'us-eastern' when p_lon > -101.5 then 'us-central'
                  when p_lat between 31.3 and 37 and p_lon between -114.8 and -109 then 'us-arizona'
                  when p_lon > -114.5 then 'us-mountain' else 'us-pacific' end;
    else
      return jsonb_build_object('ok', false, 'reason', 'outside_area');
    end if;
  end if;

  vid := 'u-' || substr(md5(gen_random_uuid()::text), 1, 16);
  insert into venues (id, market_id, name, status, tier, address, town, website, location, added_by)
  values (vid, mkt, nm, 'active', 'listed', nullif(left(trim(p_address), 200), ''), nullif(left(trim(p_town), 80), ''),
          case when p_website ~* '^https?://' then left(p_website, 300) end, here, uid);
  insert into venue_page_requests (venue_id) values (vid) on conflict do nothing;
  return jsonb_build_object('ok', true, 'venue_id', vid, 'existing', false, 'name', nm);
end;
$$;
grant execute on function add_venue(text, double precision, double precision, text, text, text, text) to authenticated;
