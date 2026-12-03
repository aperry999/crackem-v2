-- Year in review on the You tab (Aubrey, Dec 3: "like Spotify Wrapped ... the breweries visited
-- most often ... should appear after the first weekend of December").
--
-- Shows from the Monday after the first weekend (Saturday + Sunday) of December through January 31,
-- for that calendar year (Eastern time). Admins can see it any time to check it.
-- Counts confirmed check-ins only (the same ones that count everywhere else), Jan 1 to Dec 31.

-- The Monday after the first full Saturday-Sunday weekend of December p_year.
create or replace function year_review_opens(p_year int) returns date
language sql immutable as $$
  select d + 2 from (
    select (make_date(p_year, 12, 1) + ((6 - extract(dow from make_date(p_year, 12, 1))::int + 7) % 7)) as d
  ) s;  -- d = first Saturday of December
$$;

-- Which year's review is showing now (null = none).
create or replace function year_review_year() returns int
language sql stable security definer set search_path = public as $$
  select case
    when (now() at time zone 'America/New_York')::date >= year_review_opens(y) then y
    when (now() at time zone 'America/New_York')::date <= make_date(y, 1, 31) then y - 1
    else null end
  from (select extract(year from now() at time zone 'America/New_York')::int as y) s;
$$;
grant execute on function year_review_year() to authenticated;

create or replace function year_in_review(p_year int default null)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  yr int := coalesce(p_year, year_review_year());
  y0 timestamptz;
  y1 timestamptz;
  res jsonb;
begin
  if uid is null then return null; end if;
  -- Outside the window only admins can look (any year).
  if yr is null or (yr is distinct from year_review_year() and not is_admin()) then
    if not is_admin() then return null; end if;
    yr := coalesce(p_year, extract(year from now() at time zone 'America/New_York')::int);
  end if;
  y0 := make_timestamptz(yr, 1, 1, 0, 0, 0, 'America/New_York');
  y1 := make_timestamptz(yr + 1, 1, 1, 0, 0, 0, 'America/New_York');

  with mine as (
    select c.venue_id, c.confirmed_at, v.name, v.town, coalesce(v.state, m.state) as state
      from checkins c join venues v on v.id = c.venue_id join markets m on m.id = v.market_id
     where c.user_id = uid and c.status = 'confirmed' and c.confirmed_at >= y0 and c.confirmed_at < y1
       and v.test_owner is null
  ), per as (
    select venue_id, max(name) as name, max(town) as town, max(state) as state,
           count(*) as visits, min(confirmed_at) as first_at, max(confirmed_at) as last_at
      from mine group by venue_id
  ), dow as (
    select to_char(confirmed_at at time zone 'America/New_York', 'FMDay') as day, count(*) n
      from mine group by 1 order by 2 desc, 1 limit 1
  ), mon as (
    select to_char(confirmed_at at time zone 'America/New_York', 'FMMonth') as month, count(*) n
      from mine group by 1 order by 2 desc, 1 limit 1
  )
  select jsonb_build_object(
    'year', yr,
    'visits', (select count(*) from mine),
    'breweries', (select count(*) from per),
    'new_breweries', (select count(*) from per p where not exists (
        select 1 from checkins c where c.user_id = uid and c.venue_id = p.venue_id
           and c.status = 'confirmed' and c.confirmed_at < y0)),
    'towns', (select count(distinct coalesce(town, venue_id)) from per),
    'states', (select count(distinct state) from per where state is not null),
    'top_day', (select day from dow),
    'top_month', (select month from mon),
    'first', (select jsonb_build_object('venue_id', venue_id, 'name', name, 'at', confirmed_at)
                from mine order by confirmed_at limit 1),
    'redeemed', (select count(*) from incentive_redemptions r
                  where r.user_id = uid and r.redeemed_at >= y0 and r.redeemed_at < y1),
    'top', coalesce((select jsonb_agg(jsonb_build_object('venue_id', venue_id, 'name', name, 'town', town,
                                                          'state', state, 'visits', visits, 'last_at', last_at)
                                       order by visits desc, last_at desc)
                       from (select * from per order by visits desc, last_at desc limit 5) t), '[]'::jsonb)
  ) into res;
  return res;
end;
$$;
grant execute on function year_in_review(int) to authenticated;
