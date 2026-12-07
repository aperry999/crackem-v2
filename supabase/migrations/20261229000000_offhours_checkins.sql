-- Off-hours check-ins (Aubrey, Dec 7): watch for check-ins at a time the venue's listed hours
-- say it's closed, and flag any person + venue pair where it happens more than twice.
-- Only venues with known hours count (website or brewery-set); Listed venues have none.
-- A check-in's time is when the person was there (dwell start), else when it was saved.
-- Many different people at one venue usually means the hours are wrong, not the people.

create or replace function checkin_off_hours(p_days int default 90)
returns table (checkin_id bigint, user_id uuid, venue_id text, at timestamptz)
language sql stable security definer set search_path = public as $$
  select c.id, c.user_id, c.venue_id, coalesce(c.dwell_from, c.created_at)
    from checkins c
    join venues v on v.id = c.venue_id
    left join markets m on m.id = v.market_id
   where c.source = 'app'
     and coalesce(c.dwell_from, c.created_at) > now() - make_interval(days => greatest(1, least(p_days, 365)))
     and v.hours is not null and v.hours <> '{}'::jsonb and v.hours_source is not null
     and (venue_open_status(v.hours, coalesce(nullif(m.tz, 'UTC'), 'America/New_York'), coalesce(c.dwell_from, c.created_at))).open_now = false;
$$;
revoke all on function checkin_off_hours(int) from public, anon, authenticated;

-- Staff screen: flagged person + venue pairs (3 or more off-hours check-ins), and venues where
-- several people checked in off-hours (likely wrong hours).
create or replace function admin_offhours_checkins(p_days int default 90)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare res jsonb;
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  with o as (select * from checkin_off_hours(p_days)),
  pairs as (
    select o.user_id, o.venue_id, count(*) as n, max(o.at) as last_at,
           (array_agg(o.at order by o.at desc))[1:5] as recent
      from o group by o.user_id, o.venue_id having count(*) > 2
  ),
  venues_ as (
    select o.venue_id, count(distinct o.user_id) as people, count(*) as n, max(o.at) as last_at
      from o group by o.venue_id having count(distinct o.user_id) >= 3
  )
  select jsonb_build_object(
    'days', p_days,
    'flags', coalesce((select jsonb_agg(jsonb_build_object(
        'user_id', p.user_id,
        'who', coalesce(nullif(pr.trivia_name, ''), nullif(pr.display_name, ''), u.email, left(p.user_id::text, 8)),
        'venue_id', p.venue_id, 'venue', v.name, 'tz', coalesce(nullif(m.tz, 'UTC'), 'America/New_York'),
        'count', p.n, 'last_at', p.last_at, 'recent', to_jsonb(p.recent),
        'others_here', (select count(distinct o2.user_id) - 1 from o o2 where o2.venue_id = p.venue_id))
        order by p.n desc, p.last_at desc)
      from pairs p join venues v on v.id = p.venue_id left join markets m on m.id = v.market_id
      left join profiles pr on pr.id = p.user_id left join auth.users u on u.id = p.user_id), '[]'::jsonb),
    'venues', coalesce((select jsonb_agg(jsonb_build_object('venue_id', x.venue_id, 'venue', v.name,
        'people', x.people, 'count', x.n, 'last_at', x.last_at) order by x.people desc)
      from venues_ x join venues v on v.id = x.venue_id), '[]'::jsonb),
    'total', (select count(*) from o))
  into res;
  return res;
end;
$$;
grant execute on function admin_offhours_checkins(int) to authenticated;
