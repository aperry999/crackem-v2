-- A test brewery runs on the time zone of the phone that placed it (Aubrey, Dec 15), so staff
-- testing abroad (Spain) schedule Liebation nights in local time. Real breweries are unchanged:
-- venues.tz is only ever set here, for test breweries.
alter table venues add column if not exists tz text;

drop function if exists admin_place_test_venue(double precision, double precision);
create or replace function admin_place_test_venue(p_lat double precision, p_lon double precision, p_tz text default null)
returns text
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  vid text := 'test-' || left(replace(auth.uid()::text, '-', ''), 12);
  zone text := case when exists (select 1 from pg_timezone_names where name = p_tz) then p_tz end;
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  insert into venues (id, market_id, name, status, tier, location, test_owner, state, tz)
  values (vid, 'test', 'Test brewery', 'active', 'listed',
          st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography, uid, 'FL', zone)
  on conflict (id) do update set location = excluded.location, status = 'active',
          tz = coalesce(excluded.tz, venues.tz), updated_at = now();
  return vid;
end;
$$;
revoke all on function admin_place_test_venue(double precision, double precision, text) from public, anon;
grant execute on function admin_place_test_venue(double precision, double precision, text) to authenticated;

create or replace function venue_tz(p_venue text) returns text
language sql stable security definer set search_path = public as $$
  select coalesce(v.tz, nullif(m.tz, 'UTC'), 'America/New_York')
    from venues v join markets m on m.id = v.market_id where v.id = p_venue;
$$;
