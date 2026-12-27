-- Home search finds breweries by place too (Aubrey, Dec 25): "Asheville", "Asheville NC",
-- "Winter Garden", "Tampa Florida" list the breweries there, for travel planning. Every word
-- must match the brewery's name, its town, or its state (code or full name). Name matches
-- come first (nearest first); place-only matches follow alphabetically. Up to 100 results.

create or replace function search_key(p text) returns text
language sql immutable as $$
  select name_key(translate(lower(coalesce(p, '')), 'áàâäãéèêëíìîïóòôöõúùûüñçß', 'aaaaaeeeeiiiiooooouuuuncs'));
$$;

-- Town for venues saved without one: the part of the address after the last comma.
create or replace function venue_place(p_town text, p_address text) returns text
language sql immutable as $$
  select coalesce(nullif(trim(p_town), ''), nullif(trim(regexp_replace(coalesce(p_address, ''), '^.*,', '')), ''));
$$;

create or replace function us_state_code(p text) returns text
language sql immutable as $$
  select t.b from (values
    ('alabama','AL'),('alaska','AK'),('arizona','AZ'),('arkansas','AR'),('california','CA'),('colorado','CO'),
    ('connecticut','CT'),('delaware','DE'),('districtofcolumbia','DC'),('florida','FL'),('georgia','GA'),('hawaii','HI'),
    ('idaho','ID'),('illinois','IL'),('indiana','IN'),('iowa','IA'),('kansas','KS'),('kentucky','KY'),('louisiana','LA'),
    ('maine','ME'),('maryland','MD'),('massachusetts','MA'),('michigan','MI'),('minnesota','MN'),('mississippi','MS'),
    ('missouri','MO'),('montana','MT'),('nebraska','NE'),('nevada','NV'),('newhampshire','NH'),('newjersey','NJ'),
    ('newmexico','NM'),('newyork','NY'),('northcarolina','NC'),('northdakota','ND'),('ohio','OH'),('oklahoma','OK'),
    ('oregon','OR'),('pennsylvania','PA'),('rhodeisland','RI'),('southcarolina','SC'),('southdakota','SD'),
    ('tennessee','TN'),('texas','TX'),('utah','UT'),('vermont','VT'),('virginia','VA'),('washington','WA'),
    ('westvirginia','WV'),('wisconsin','WI'),('wyoming','WY')) t(a, b)
   where length(search_key(p)) >= 2 and (t.a = search_key(p) or lower(t.b) = search_key(p))
   limit 1;
$$;

create or replace function search_venues(p_q text, p_lat double precision default null, p_lon double precision default null)
returns table (venue_id text, name text, town text, state text, tier text, miles double precision)
language sql stable security definer set search_path = public as $$
  with q as (
    select search_key(p_q) as whole,
           -- Two-word state names typed as words ("North Carolina", "New York") count as one word.
           coalesce(array(select search_key(w) from regexp_split_to_table(
                      regexp_replace(lower(p_q), '\m(north|south|west|new|rhode|district of)\s+(carolina|dakota|virginia|hampshire|jersey|mexico|york|island|columbia)\M', '\1\2', 'g'),
                      '[\s,]+') w
                     where search_key(w) <> ''
                       and search_key(w) not in ('the', 'brewery', 'breweries', 'brewing', 'brew', 'brewpub', 'in', 'near',
                                                 'company', 'co', 'beer', 'beers', 'taproom', 'and', 'of')), '{}') as words
  ),
  qw as materialized (select w, us_state_code(w) as st from q, unnest(q.words) w),
  c as materialized (
    select v.id, v.name, coalesce(v.town, venue_place(v.town, v.address)) as town, coalesce(v.state, m.state) as state, v.tier,
           v.location, search_key(v.name) as nk, search_key(venue_place(v.town, v.address)) as pk,
           upper(coalesce(v.state, m.state)) as sc
      from venues v join markets m on m.id = v.market_id
     where v.status = 'active'
       and (v.test_owner is null or sees_test_venue(v.test_owner))
  ),
  hit as (
    select c.*, q.whole,
           (c.nk like '%' || q.whole || '%'
              or (cardinality(q.words) > 0 and not exists (select 1 from unnest(q.words) w where c.nk not like '%' || w || '%'))) as by_name
      from c, q
     where length(q.whole) >= 2
       and (c.nk like '%' || q.whole || '%'
            or c.pk = q.whole
            or (cardinality(q.words) > 0
                and not exists (select 1 from qw
                                 where c.nk not like '%' || qw.w || '%'
                                   and not (c.pk like '%' || qw.w || '%' and length(qw.w) >= 3)
                                   and c.sc is distinct from qw.st)
                -- a state alone isn't enough: something must match the name or the town
                and exists (select 1 from unnest(q.words) w
                             where c.nk like '%' || w || '%' or (c.pk like '%' || w || '%' and length(w) >= 3))))
  )
  select h.id, h.name, h.town, h.state, h.tier, h.mi
    from (select hit.*, case when p_lat is null or hit.location is null then null
                             else st_distance(hit.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) / 1609.34 end as mi
            from hit) h
   order by h.nk like h.whole || '%' desc, h.by_name desc,
            case when h.by_name then h.mi end nulls last, h.name
   limit 100;
$$;
