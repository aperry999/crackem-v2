-- Weekly KPI numbers for the Monday report (pipeline/kpis.py). Service role only.
-- Counts leave out staff accounts (admins) and test venues; staff activity is reported on its own line.
create or replace function admin_kpis(p_from timestamptz, p_to timestamptz) returns jsonb
language sql stable security definer set search_path = public as $$
  with staff as (select user_id from admins),
  real_venues as (select id, market_id from venues where test_owner is null),
  ci as (
    select c.* , v.market_id from checkins c join real_venues v on v.id = c.venue_id
     where c.status = 'confirmed' and c.confirmed_at >= p_from and c.confirmed_at < p_to
       and c.user_id not in (select user_id from staff)),
  started as (
    select c.* from checkins c join real_venues v on v.id = c.venue_id
     where c.created_at >= p_from and c.created_at < p_to and c.user_id not in (select user_id from staff)),
  tr as (
    select r.* from trivia_rounds r join real_venues v on v.id = r.venue_id
     where r.finished_at >= p_from and r.finished_at < p_to and r.user_id not in (select user_id from staff)),
  ck as (
    select p.* from crackit_plays p
     where p.started_at >= p_from and p.started_at < p_to and p.user_id not in (select user_id from staff)
       and (p.venue_id is null or p.venue_id in (select id from real_venues))),
  sp as (
    select s.* from spin_results s join real_venues v on v.id = s.venue_id
     where s.spun_at >= p_from and s.spun_at < p_to and s.user_id not in (select user_id from staff)),
  dn as (
    select n.* from dc_nights n join real_venues v on v.id = n.venue_id
     where n.status = 'finished' and n.finished_at >= p_from and n.finished_at < p_to),
  dp as (select p.* from dc_players p join dn on dn.id = p.night_id where not p.is_admin),
  rep as (
    select r.* from venue_reports r
     where r.created_at >= p_from and r.created_at < p_to and r.user_id not in (select user_id from staff)),
  active as (
    select user_id from ci union select user_id from tr union select user_id from ck
    union select user_id from sp union select user_id from dp union select user_id from rep),
  ci_users as (select user_id, count(*) n from ci group by 1)
  select jsonb_build_object(
    'new_accounts', (select count(*) from profiles where created_at >= p_from and created_at < p_to
                       and id not in (select user_id from staff)),
    'total_accounts', (select count(*) from profiles where created_at < p_to and id not in (select user_id from staff)),
    'active_users', (select count(*) from active),
    'checkins', (select count(*) from ci),
    'checkin_users', (select count(*) from ci_users),
    'repeat_users', (select count(*) from ci_users where n >= 2),
    'checkin_venues', (select count(distinct venue_id) from ci),
    'checkins_auto', (select count(*) from ci where method in ('auto', 'departure')),
    'checkins_tap', (select count(*) from ci where method = 'tap'),
    'checkins_started', (select count(*) from started),
    'first_checkins', (select count(distinct user_id) from ci where not exists (
                         select 1 from checkins o where o.user_id = ci.user_id and o.status = 'confirmed' and o.confirmed_at < p_from)),
    'checkins_by_market', (select coalesce(jsonb_object_agg(market_id, n), '{}') from
                             (select coalesce(m.name, ci.market_id) market_id, count(*) n from ci left join markets m on m.id = ci.market_id group by 1) x),
    'top_venues', (select coalesce(jsonb_agg(jsonb_build_object('venue', v.name, 'checkins', x.n) order by x.n desc, v.name), '[]')
                     from (select venue_id, count(*) n from ci group by 1 order by 2 desc limit 5) x join venues v on v.id = x.venue_id),
    'trivia_rounds', (select count(*) from tr),
    'trivia_players', (select count(distinct user_id) from tr),
    'trivia_venues', (select count(distinct venue_id) from tr),
    'trivia_avg_correct', (select round(avg(correct), 1) from tr),
    'crackit_plays', (select count(*) from ck),
    'crackit_players', (select count(distinct user_id) from ck),
    'crackit_solved', (select count(*) from ck where solved),
    'spins', (select count(*) from sp),
    'spin_prizes', (select count(*) from sp where is_prize),
    'spin_prizes_redeemed', (select count(*) from sp where is_prize and redeemed_at is not null),
    'incentive_redemptions', (select count(*) from incentive_redemptions r
                                where r.redeemed_at >= p_from and r.redeemed_at < p_to and r.user_id not in (select user_id from staff)),
    'dc_nights', (select count(*) from dn),
    'dc_players', (select count(*) from dp),
    'reports', (select count(*) from rep),
    'breweries_added', (select count(*) from venues where created_at >= p_from and created_at < p_to
                          and added_by is not null and added_by not in (select user_id from staff)),
    'plus_active', (select count(*) from plus_members where status = 'active' and coalesce(valid_until, p_to) >= p_to),
    'staff_checkins', (select count(*) from checkins c where c.status = 'confirmed' and c.confirmed_at >= p_from
                         and c.confirmed_at < p_to and c.user_id in (select user_id from staff)),
    'staff_trivia_rounds', (select count(*) from trivia_rounds r where r.finished_at >= p_from and r.finished_at < p_to
                              and r.user_id in (select user_id from staff))
  );
$$;
revoke execute on function admin_kpis(timestamptz, timestamptz) from public, anon, authenticated;
