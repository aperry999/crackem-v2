-- Year in review starts with 2027 (Aubrey asked for it "next year"; v2 only has a few weeks of
-- 2026 check-ins). Users first see it Dec 6, 2027. Admins can still preview any year.
-- To show a year earlier, change app_config 'year_review_first_year'.
insert into app_config (key, value) values ('year_review_first_year', '2027')
on conflict (key) do nothing;

create or replace function year_review_year() returns int
language sql stable security definer set search_path = public as $$
  select case when r < coalesce((select value::int from app_config where key = 'year_review_first_year'), 0)
              then null else r end
  from (
    select case
      when (now() at time zone 'America/New_York')::date >= year_review_opens(y) then y
      when (now() at time zone 'America/New_York')::date <= make_date(y, 1, 31) then y - 1
      else null end as r
    from (select extract(year from now() at time zone 'America/New_York')::int as y) s
  ) t;
$$;
