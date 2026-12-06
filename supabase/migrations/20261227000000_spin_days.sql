-- Spin Day on more than one day (Aubrey, Dec 6): a brewery picks any set of weekdays, and Spin Day
-- shows on its page only on those days. On other days the page shows nothing (staff and the
-- test brewery's owner still see it any day, to demo it).
alter table venue_spins add column if not exists spin_days int[];
update venue_spins set spin_days = array[spin_dow] where spin_days is null;
alter table venue_spins alter column spin_days set default '{2}';
alter table venue_spins alter column spin_days set not null;
alter table venue_spins drop constraint if exists venue_spins_spin_days_check;
alter table venue_spins add constraint venue_spins_spin_days_check
  check (cardinality(spin_days) between 1 and 7 and spin_days <@ array[0,1,2,3,4,5,6]);

-- "Tuesdays", "Tuesdays and Fridays", "Mondays, Wednesdays and Fridays", "every day".
create or replace function spin_days_text(p_days int[]) returns text
language sql immutable as $$
  with d as (select distinct x from unnest(p_days) x order by x),
       n as (select array_agg(trim(to_char(date '2026-12-06' + x, 'Day')) || 's' order by x) a from d)  -- Dec 6 2026 is a Sunday
  select case when cardinality(a) = 7 then 'every day'
              when cardinality(a) = 1 then a[1]
              else array_to_string(a[1:cardinality(a) - 1], ', ') || ' and ' || a[cardinality(a)] end
    from n;
$$;

create or replace function spin_status(p_venue text)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  s venue_spins;
  v venues;
  today date;
  r spin_results;
  is_day boolean;
  demo boolean;
begin
  if not flag_on('spin_day') then return null; end if;
  select * into s from venue_spins where venue_id = p_venue and active;
  if not found then return null; end if;
  select * into v from venues where id = p_venue;
  today := venue_local_date(p_venue);
  is_day := extract(dow from today)::int = any(s.spin_days);
  demo := is_admin() or (v.test_owner is not null and v.test_owner is not distinct from auth.uid());
  select * into r from spin_results where user_id = auth.uid() and venue_id = p_venue and local_date = today;
  if not is_day and not demo and r.id is null then return null; end if;   -- only on the picked days
  return jsonb_build_object(
    'day_name', trim(to_char(today, 'Day')),
    'days', spin_days_text(s.spin_days),
    'is_day', is_day,
    'can_spin', auth.uid() is not null and r.id is null and (is_day or demo),
    'prizes', (select jsonb_agg(p->>'label') from jsonb_array_elements(s.prizes) p),
    'result', case when r.id is null then null else jsonb_build_object(
       'id', r.id, 'prize_index', r.prize_index, 'label', r.label, 'details', r.details,
       'is_prize', r.is_prize, 'redeemed_at', r.redeemed_at) end);
end;
$$;
grant execute on function spin_status(text) to anon, authenticated;

create or replace function spin_wheel(p_venue text, p_lat float8, p_lon float8, p_mocked boolean default false)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  s venue_spins;
  v venues;
  today date;
  total numeric;
  pick numeric;
  acc numeric := 0;
  idx int := 0;
  p jsonb;
  chosen jsonb;
  chosen_i int;
  rid bigint;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if not flag_on('spin_day') then return jsonb_build_object('ok', false, 'reason', 'off'); end if;
  select * into s from venue_spins where venue_id = p_venue and active;
  if not found then return jsonb_build_object('ok', false, 'reason', 'off'); end if;
  select * into v from venues where id = p_venue;
  today := venue_local_date(p_venue);
  if not (extract(dow from today)::int = any(s.spin_days)) and not is_admin() and v.test_owner is distinct from uid then
    return jsonb_build_object('ok', false, 'reason', 'not_today');
  end if;
  if p_mocked then return jsonb_build_object('ok', false, 'reason', 'mock_location'); end if;
  if v.location is null or p_lat is null
     or st_distance(v.location, st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography) > 150 then
    return jsonb_build_object('ok', false, 'reason', 'too_far');
  end if;
  perform pg_advisory_xact_lock(hashtextextended(uid::text || ':spin:' || p_venue, 0));
  if exists (select 1 from spin_results where user_id = uid and venue_id = p_venue and local_date = today) then
    return jsonb_build_object('ok', false, 'reason', 'already_spun');
  end if;
  select sum(greatest(coalesce((x->>'weight')::numeric, 1), 0)) into total from jsonb_array_elements(s.prizes) x;
  pick := random() * total;
  for p in select * from jsonb_array_elements(s.prizes) loop
    acc := acc + greatest(coalesce((p->>'weight')::numeric, 1), 0);
    if chosen is null and pick < acc then chosen := p; chosen_i := idx; end if;
    idx := idx + 1;
  end loop;
  if chosen is null then chosen := s.prizes -> (jsonb_array_length(s.prizes) - 1); chosen_i := jsonb_array_length(s.prizes) - 1; end if;
  insert into spin_results (venue_id, user_id, local_date, prize_index, label, details, is_prize)
  values (p_venue, uid, today, chosen_i, chosen->>'label', nullif(chosen->>'details', ''),
          coalesce((chosen->>'no_prize')::boolean, false) = false)
  returning id into rid;
  return jsonb_build_object('ok', true, 'id', rid, 'prize_index', chosen_i, 'label', chosen->>'label',
                            'details', nullif(chosen->>'details', ''),
                            'is_prize', coalesce((chosen->>'no_prize')::boolean, false) = false);
end;
$$;
grant execute on function spin_wheel(text, float8, float8, boolean) to authenticated;

-- Staff: set a brewery's wheel in Edit listing, with any set of days (0 Sunday ... 6 Saturday).
create or replace function admin_set_spin_days(p_venue text, p_active boolean, p_days int[], p_prizes jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare days int[] := coalesce((select array_agg(distinct x order by x) from unnest(p_days) x), '{2}');
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if not p_active and p_prizes is null then
    update venue_spins set active = false, updated_at = now() where venue_id = p_venue;
    return jsonb_build_object('ok', true, 'active', false);
  end if;
  insert into venue_spins (venue_id, active, spin_dow, spin_days, prizes) values (p_venue, p_active, days[1], days, p_prizes)
  on conflict (venue_id) do update set active = excluded.active, spin_dow = excluded.spin_dow,
    spin_days = excluded.spin_days, prizes = excluded.prizes, updated_at = now();
  return jsonb_build_object('ok', true, 'active', p_active);
end;
$$;
revoke all on function admin_set_spin_days(text, boolean, int[], jsonb) from public, anon;
grant execute on function admin_set_spin_days(text, boolean, int[], jsonb) to authenticated;

-- The old one-day setter (app builds before this change) keeps working.
create or replace function admin_set_spin(p_venue text, p_active boolean, p_dow int, p_prizes jsonb)
returns jsonb
language sql security definer set search_path = public as $$
  select admin_set_spin_days(p_venue, p_active, array[coalesce(p_dow, 2)], p_prizes);
$$;

create or replace function admin_get_spin(p_venue text)
returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('active', active, 'spin_dow', spin_dow, 'spin_days', to_jsonb(spin_days), 'prizes', prizes)
    from venue_spins where venue_id = p_venue and is_admin();
$$;
grant execute on function admin_get_spin(text) to authenticated;
