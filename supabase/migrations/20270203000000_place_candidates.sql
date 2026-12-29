-- Add a brewery finds craft beer bars, taprooms and bottle shops (Aubrey, Dec 29: "99 Bottles"
-- in Sarasota couldn't be found; "I want the least amount of work the user has to do").
--
-- place_candidates holds Overture places that aren't Crackem venues: bars, plus restaurants and
-- stores whose name says beer (pipeline/overture_candidates.py, monthly). They never show on
-- Near me, the map or anywhere else; only Add a brewery's search sees them. Picking one and
-- confirming makes it a Listed venue with Overture's address, website and Instagram.
--
-- find_venues also tolerates a longer or reworded name ("99 bottles craft beer and wine bar")
-- and has no distance limit: the best match comes first, then the nearest.

create extension if not exists pg_trgm with schema extensions;
set search_path = public, extensions;   -- for gin_trgm_ops below (live Supabase keeps extensions there)

create or replace function place_norm(p text) returns text
language sql immutable as $$
  select trim(regexp_replace(regexp_replace(
           translate(lower(coalesce(p, '')), 'áàâäãåéèêëíìîïóòôöõúùûüñç', 'aaaaaaeeeeiiiiooooouuuunc'),
           '[^a-z0-9]+', ' ', 'g'), '^\s*the\s+', ''));
$$;

create table if not exists place_candidates (
  id          text primary key,             -- 'ov-' + 16 hex, the id it gets as a venue
  overture_id text not null unique,
  name        text not null,                -- display name ("99 Bottles")
  search_name text not null,                -- place_norm of Overture's full name
  category    text,
  address     text,
  town        text,
  state       text,
  website     text,
  instagram   text,
  location    geography(point, 4326) not null,
  release     text not null,
  loaded_at   timestamptz not null default now()
);
create index if not exists place_candidates_search on place_candidates using gin (search_name gin_trgm_ops);
create index if not exists place_candidates_location on place_candidates using gist (location);
alter table place_candidates enable row level security;   -- no policies: only the functions below read it
create index if not exists venues_overture_id on venues (overture_id);   -- the loader's "already a venue" check

-- Loader (service role): upsert one batch from the monthly Overture read.
create or replace function load_place_candidates(p_rows jsonb, p_release text) returns int
language sql volatile security definer set search_path = public as $$
  with ins as (
    insert into place_candidates (id, overture_id, name, search_name, category, address, town, state, website, instagram,
                                  location, release, loaded_at)
    select r->>'id', r->>'overture_id', left(r->>'name', 120), place_norm(r->>'full_name'), r->>'category',
           nullif(left(r->>'address', 200), ''), nullif(left(r->>'town', 80), ''), nullif(r->>'state', ''),
           case when r->>'website' ~* '^https?://' then left(r->>'website', 300) end, nullif(r->>'instagram', ''),
           st_setsrid(st_makepoint((r->>'lon')::float, (r->>'lat')::float), 4326)::geography, p_release, now()
      from jsonb_array_elements(p_rows) r
     where not exists (select 1 from venues v where v.id = r->>'id' or v.overture_id = r->>'overture_id')
    on conflict (overture_id) do update set
      name = excluded.name, search_name = excluded.search_name, category = excluded.category, address = excluded.address,
      town = excluded.town, state = excluded.state, website = excluded.website, instagram = excluded.instagram,
      location = excluded.location, release = excluded.release, loaded_at = excluded.loaded_at
    returning 1)
  select count(*)::int from ins;
$$;

-- After every batch of a release loaded: drop places gone from Overture and any that became venues.
create or replace function finish_place_candidates(p_release text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare old_n int; dup_n int;
begin
  delete from place_candidates where release <> p_release;
  get diagnostics old_n = row_count;
  delete from place_candidates c using venues v where v.id = c.id or v.overture_id = c.overture_id;
  get diagnostics dup_n = row_count;
  return jsonb_build_object('removed_old', old_n, 'removed_now_venues', dup_n,
                            'total', (select count(*) from place_candidates));
end $$;
revoke execute on function load_place_candidates(jsonb, text), finish_place_candidates(text) from public, anon, authenticated;

-- Search for Add a brewery. Same signature and columns as before, so older apps get it too;
-- candidates come back with hidden = true, like city-guide venues, so tapping one asks to add it.
create or replace function find_venues(p_q text, p_lat double precision default null, p_lon double precision default null)
returns table(id text, name text, town text, address text, miles double precision, lat double precision, lon double precision, hidden boolean)
language sql stable security definer set search_path = public, extensions set pg_trgm.similarity_threshold = 0.4 as $$
  with q as (
    select place_norm(p_q) qn,
           array_to_string((string_to_array(place_norm(p_q), ' '))[1:2], ' ') q2,
           replace(replace(replace(trim(coalesce(p_q, '')), '%', ''), '_', ''), ' ', '') raw,
           case when p_lat is not null and p_lon is not null
                then st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography end here
  ), hits as (
    select v.id, v.name, v.town, v.address, v.location, v.status = 'city_guide' hidden, place_norm(v.name) n,
           place_norm(concat_ws(' ', v.name, v.town, v.state)) hay, 0.05 bonus
      from venues v, q
     where v.status in ('active', 'city_guide') and v.test_owner is null and length(q.qn) >= 2
       and (place_norm(v.name) like '%' || q.q2 || '%' or place_norm(v.name) % q.qn
            or replace(v.name, ' ', '') ilike '%' || q.raw || '%')
    union all
    select c.id, c.name, c.town, c.address, c.location, true, c.search_name,
           c.search_name || ' ' || place_norm(concat_ws(' ', c.town, c.state)), 0
      from place_candidates c, q
     where length(q.qn) >= 2 and (c.search_name like '%' || q.q2 || '%' or c.search_name % q.qn)
       and not exists (select 1 from venues v where v.status in ('active', 'city_guide') and v.location is not null
                         and st_dwithin(v.location, c.location, 100) and venue_first_word(v.name) = venue_first_word(c.name))
  ), scored as (
    -- Share of the typed words found in the name, town or state ("99 bottles sarasota"), how alike
    -- the names are for a reworded one, or a short name found whole in a long search ("99 Bottles"
    -- in "99 bottles craft beer and wine bar"); existing venues win a tie.
    select h.*, greatest(
             (select count(*) from unnest(string_to_array(q.qn, ' ')) t where (' ' || h.hay || ' ') like '% ' || t || ' %')::float
               / greatest(cardinality(string_to_array(q.qn, ' ')), 1),
             similarity(h.n, q.qn),
             -- a name of two or more words typed in full inside a longer search
             case when h.n like '% %' then 0.8 * word_similarity(h.n, q.qn) else 0 end) + h.bonus score
      from hits h, q
  )
  select h.id, h.name, h.town, h.address,
         case when q.here is null or h.location is null then null else st_distance(h.location, q.here) / 1609.34 end,
         st_y(h.location::geometry), st_x(h.location::geometry), h.hidden
    from scored h, q
   order by round(h.score::numeric * 10) desc, st_distance(h.location, q.here) nulls last, h.name
   limit 8;
$$;

-- Adding a picked candidate: it becomes a venue with Overture's details, under the candidate's id.
-- When the pick is a candidate, only a same-name venue nearby counts as "already on Crackem"
-- (a different bar 40 m away in the same plaza isn't the same place).
create or replace function add_venue(p_name text, p_lat double precision, p_lon double precision, p_address text default null,
                                     p_town text default null, p_website text default null, p_osm text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  here geography := st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography;
  nm text := left(trim(p_name), 80);
  ex venues;
  cand place_candidates;
  mkt text;
  vid text;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if length(nm) < 2 or p_lat is null or p_lon is null then raise exception 'name and location needed'; end if;
  if (select count(*) from venues where added_by = uid and created_at > now() - interval '1 day') >= 3 then
    return jsonb_build_object('ok', false, 'reason', 'too_many');
  end if;
  select * into cand from place_candidates c
   where st_dwithin(c.location, here, 10) and venue_first_word(c.name) = venue_first_word(nm)
   order by st_distance(c.location, here) limit 1;
  select * into ex from venues v
   where v.status in ('active', 'city_guide', 'auto_hidden') and v.location is not null and v.test_owner is null
     and ((cand.id is null and st_dwithin(v.location, here, 60))
          or (st_dwithin(v.location, here, 300)
              and lower(split_part(v.name, ' ', 1)) = lower(split_part(nm, ' ', 1))))
   order by (v.status = 'auto_hidden'), st_distance(v.location, here) limit 1;
  if found then
    if ex.status = 'city_guide' then
      update venues set status = 'active', added_by = coalesce(added_by, uid), updated_at = now() where id = ex.id;
    elsif ex.status = 'auto_hidden' then
      update venues set overrides = overrides - 'status' - 'hidden_rule' - 'hidden_at', status = 'active',
                        reopened_at = now(), updated_at = now()
       where id = ex.id;
      perform email_aubrey('Crackem: hidden brewery brought back: ' || ex.name,
        'A Crackem user added ' || nm || ', which matched ' || ex.name || ' (' || coalesce(ex.town, '') || ' '
        || coalesce(ex.state, '') || '), hidden automatically by the rule ' || coalesce(ex.overrides->>'hidden_rule', '?')
        || ' on ' || coalesce(ex.overrides->>'hidden_at', '?') || '.' || chr(10) || chr(10)
        || 'It is active again and marked reopened, so the rules will not hide it again.' || chr(10)
        || 'Id ' || ex.id);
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

  vid := case when cand.id is not null and not exists (select 1 from venues where id = cand.id) then cand.id
              else 'u-' || substr(md5(gen_random_uuid()::text), 1, 16) end;
  insert into venues (id, market_id, name, status, tier, address, town, state, website, instagram_handle, overture_id, location, added_by)
  values (vid, mkt, nm, 'active', 'listed',
          coalesce(nullif(left(trim(p_address), 200), ''), cand.address), coalesce(nullif(left(trim(p_town), 80), ''), cand.town),
          cand.state, coalesce(case when p_website ~* '^https?://' then left(p_website, 300) end, cand.website),
          cand.instagram, case when vid = cand.id then cand.overture_id end, here, uid);
  if cand.id is not null then delete from place_candidates where id = cand.id; end if;
  insert into venue_page_requests (venue_id) values (vid) on conflict do nothing;
  return jsonb_build_object('ok', true, 'venue_id', vid, 'existing', false, 'name', nm);
end $$;
