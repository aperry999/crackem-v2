-- Liebation city league (Aubrey, Dec 15): monthly standings per market for breweries and players.
-- Database objects keep the dc_ prefix.
--
-- Per player-night: per_q = night score / scored questions (so nights with more questions compare
-- fairly). A brewery's night score = average per_q of its top dc_league_top_n eligible players
-- (confirmed check-in, not staff, didn't leave); the night counts only with at least
-- dc_league_min_players eligible players and never for a rematch. Brewery month = average of its
-- counted nights (ranked with >= dc_league_min_nights). Player month = sum of their best
-- dc_league_player_best per_q nights in that market (eligible, non-rematch nights, any brewery).
-- Months are the brewery's local month. Standings live in dc_league, refreshed when each night
-- finishes; past months are kept. They're shown when the market has >= dc_league_show_min_venues
-- breweries with a counted night that month (staff always see them).
-- Month end (hourly check, market time): the month is frozen and the #1 brewery and #1 player are
-- crowned (only if the league was shown that month). The champion brewery's TV says "Reigning
-- champion" the next month; the player champion earns the "City's Best Liar" badge.

insert into app_config (key, value) values
  ('dc_league_top_n', '5'), ('dc_league_min_players', '5'), ('dc_league_min_nights', '2'),
  ('dc_league_player_best', '3'), ('dc_league_show_min_venues', '3')
on conflict (key) do nothing;

alter table dc_players add column if not exists per_q numeric;
alter table dc_nights add column if not exists league_score numeric;
alter table dc_nights add column if not exists league_eligible int;
alter table dc_nights add column if not exists league_counted boolean;
alter table dc_nights add column if not exists scored_q int;

create table if not exists dc_league (
  market_id  text not null references markets(id) on delete cascade,
  month      date not null,                                  -- first day of the brewery-local month
  kind       text not null check (kind in ('venue', 'player')),
  venue_id   text references venues(id) on delete cascade,
  user_id    uuid references auth.users(id) on delete cascade,
  score      numeric not null,
  rank       int,                                            -- null: not ranked (too few nights)
  nights     int not null,
  champion   boolean not null default false,
  updated_at timestamptz not null default now(),
  check ((kind = 'venue') = (venue_id is not null) and (kind = 'player') = (user_id is not null))
);
create unique index if not exists dc_league_row on dc_league (market_id, month, kind, coalesce(venue_id, ''), coalesce(user_id::text, ''));
alter table dc_league enable row level security;   -- read through the functions below

create table if not exists dc_league_months (
  market_id        text not null references markets(id) on delete cascade,
  month            date not null,
  crowned_at       timestamptz not null default now(),
  champion_venue   text references venues(id) on delete set null,
  champion_user    uuid references auth.users(id) on delete set null,
  primary key (market_id, month)
);
alter table dc_league_months enable row level security;

insert into badges (key, name, blurb, unit, levels, flag, sort, active) values
  ('cityliar', 'City''s Best Liar', 'Finish a month as your city''s top Liebation player.', 'months crowned', '{1}', 'dont_crack', 101, true)
on conflict (key) do nothing;

-- A league setting for a market (market override, else the default).
create or replace function dc_cfg_market(p_key text, p_market text) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce((select value from app_config where key = p_key || ':market:' || p_market),
                  (select value from app_config where key = p_key))::numeric;
$$;

-- Recompute one market's month. A crowned month is frozen.
create or replace function dc_league_refresh(p_market text, p_month date) returns void
language plpgsql volatile security definer set search_path = public as $$
declare
  min_nights int := dc_cfg_market('dc_league_min_nights', p_market);
  best int := dc_cfg_market('dc_league_player_best', p_market);
begin
  if exists (select 1 from dc_league_months where market_id = p_market and month = p_month) then return; end if;
  delete from dc_league where market_id = p_market and month = p_month;
  insert into dc_league (market_id, month, kind, venue_id, score, nights, rank)
  select p_market, p_month, 'venue', venue_id, s, k,
         case when k >= min_nights then rank() over (partition by k >= min_nights order by s desc) end
    from (select n.venue_id, avg(n.league_score) s, count(*) k
            from dc_nights n
           where n.market_id = p_market and date_trunc('month', n.local_date)::date = p_month
             and n.status = 'finished' and n.parent_night_id is null and n.league_counted
           group by n.venue_id) x;
  insert into dc_league (market_id, month, kind, user_id, score, nights, rank)
  select p_market, p_month, 'player', user_id, s, k, rank() over (order by s desc)
    from (select user_id, sum(per_q) s, count(*) k
            from (select p.user_id, p.per_q, row_number() over (partition by p.user_id order by p.per_q desc, n.id) r
                    from dc_players p join dc_nights n on n.id = p.night_id
                   where n.market_id = p_market and date_trunc('month', n.local_date)::date = p_month
                     and n.status = 'finished' and n.parent_night_id is null
                     and p.eligible and p.per_q is not null) y
           where r <= best
           group by user_id) x;
end $$;

-- Score a finished night for the league, then refresh its market's month. Called by dc_finish.
create or replace function dc_league_night(p_night bigint) returns void
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  q int;
  elig int;
begin
  select * into n from dc_nights where id = p_night;
  select count(*) into q from dc_night_questions where night_id = p_night and scored_at is not null;
  update dc_players set per_q = case when q > 0 then round(score::numeric / q, 4) end where night_id = p_night;
  select count(*) into elig from dc_players where night_id = p_night and eligible;
  update dc_nights set scored_q = q, league_eligible = elig,
         league_score = (select round(avg(per_q), 4) from (
                           select per_q from dc_players where night_id = p_night and eligible and per_q is not null
                            order by per_q desc limit dc_cfg_market('dc_league_top_n', n.market_id)::int) t),
         league_counted = n.parent_night_id is null and q > 0 and elig >= dc_cfg_market('dc_league_min_players', n.market_id)
   where id = p_night;
  perform dc_league_refresh(n.market_id, date_trunc('month', n.local_date)::date);
end $$;

-- Is the league shown for this market and month?
create or replace function dc_league_visible(p_market text, p_month date) returns boolean
language sql stable security definer set search_path = public as $$
  select (select count(*) from dc_league where market_id = p_market and month = p_month and kind = 'venue')
         >= dc_cfg_market('dc_league_show_min_venues', p_market);
$$;

-- The current month for a market (its own time zone).
create or replace function dc_league_month(p_market text) returns date
language sql stable security definer set search_path = public as $$
  select date_trunc('month', (dc_now() at time zone coalesce(nullif((select tz from markets where id = p_market), 'UTC'), 'America/New_York'))::date)::date;
$$;

-- Hourly: freeze and crown every month that has ended in its market's time zone.
create or replace function dc_league_crown_due() returns int
language plpgsql volatile security definer set search_path = public as $$
declare r record; cv text; cu uuid; c int := 0;
begin
  for r in select distinct l.market_id, l.month from dc_league l
            where l.month < dc_league_month(l.market_id)
              and not exists (select 1 from dc_league_months m where m.market_id = l.market_id and m.month = l.month) loop
    perform dc_league_refresh(r.market_id, r.month);
    cv := null; cu := null;
    if dc_league_visible(r.market_id, r.month) then
      select venue_id into cv from dc_league where market_id = r.market_id and month = r.month and kind = 'venue' and rank = 1
       order by nights desc, venue_id limit 1;
      select user_id into cu from dc_league where market_id = r.market_id and month = r.month and kind = 'player' and rank = 1
       order by nights desc, user_id limit 1;
      update dc_league set champion = true where market_id = r.market_id and month = r.month
         and ((kind = 'venue' and venue_id = cv) or (kind = 'player' and user_id = cu));
    end if;
    insert into dc_league_months (market_id, month, champion_venue, champion_user) values (r.market_id, r.month, cv, cu);
    if cu is not null then perform award_badges(cu); end if;
    c := c + 1;
  end loop;
  return c;
end $$;

-- Last month's champion brewery (for "Reigning champion" on its TV).
create or replace function dc_league_reigning(p_venue text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from dc_league_months m join venues v on v.market_id = m.market_id
                  where v.id = p_venue and m.champion_venue = p_venue
                    and m.month = (dc_league_month(v.market_id) - interval '1 month')::date);
$$;

-- What a TV or phone shows about the league for one brewery: its rank this month, the top 3,
-- and whether it's the reigning champion. Null fields when the league isn't shown.
create or replace function dc_league_brief(p_venue text) returns jsonb
language sql stable security definer set search_path = public as $$
  with v as (select id, market_id from venues where id = p_venue),
  mo as (select dc_league_month(market_id) m, market_id from v),
  vis as (select dc_league_visible(mo.market_id, mo.m) ok from mo)
  select jsonb_build_object(
    'market', (select name from markets where id = (select market_id from v)),
    'reigning', dc_league_reigning(p_venue),
    'shown', (select ok from vis),
    'rank', case when (select ok from vis) then (select rank from dc_league l, mo where l.market_id = mo.market_id and l.month = mo.m and l.kind = 'venue' and l.venue_id = p_venue) end,
    'top', case when (select ok from vis) then (select coalesce(jsonb_agg(jsonb_build_object('rank', l.rank, 'name', ve.name) order by l.rank, ve.name), '[]')
              from dc_league l join venues ve on ve.id = l.venue_id, mo
             where l.market_id = mo.market_id and l.month = mo.m and l.kind = 'venue' and l.rank <= 3) end);
$$;

-- League screen: markets with standings (staff see all; others only months that are shown).
create or replace function dc_league_markets() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', x.market_id, 'name', k.name,
                    'months', x.months) order by k.name), '[]')
    from (select market_id, jsonb_agg(month order by month desc) months
            from (select distinct market_id, month from dc_league l
                   where l.market_id <> 'test' or is_admin()) d
           where is_admin() or dc_league_visible(market_id, month)
           group by market_id) x join markets k on k.id = x.market_id;
$$;

-- League screen: one market and month. Staff also get every counted night for checking disputes.
create or replace function dc_league_standings(p_market text, p_month date default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  mon date := coalesce(p_month, dc_league_month(p_market));
  vis boolean := dc_league_visible(p_market, mon);
  adm boolean := is_admin();
  crown dc_league_months;
begin
  select * into crown from dc_league_months where market_id = p_market and month = mon;
  if not vis and not adm then
    return jsonb_build_object('market', (select name from markets where id = p_market), 'month', mon, 'shown', false,
      'need', dc_cfg_market('dc_league_show_min_venues', p_market),
      'have', (select count(*) from dc_league where market_id = p_market and month = mon and kind = 'venue'));
  end if;
  return jsonb_build_object(
    'market', (select name from markets where id = p_market), 'month', mon, 'shown', vis, 'final', crown.market_id is not null,
    'need', dc_cfg_market('dc_league_show_min_venues', p_market),
    'min_nights', dc_cfg_market('dc_league_min_nights', p_market),
    'breweries', (select coalesce(jsonb_agg(jsonb_build_object('venue_id', l.venue_id, 'name', v.name, 'score', round(l.score), 'rank', l.rank,
                    'nights', l.nights, 'champion', l.champion) order by l.rank nulls last, l.score desc), '[]')
                    from dc_league l join venues v on v.id = l.venue_id
                   where l.market_id = p_market and l.month = mon and l.kind = 'venue'),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('name', coalesce(trivia_label(l.user_id), 'Hidden player'), 'score', round(l.score),
                    'rank', l.rank, 'nights', l.nights, 'champion', l.champion, 'me', l.user_id = auth.uid()) order by l.rank, l.user_id), '[]')
                  from (select * from dc_league where market_id = p_market and month = mon and kind = 'player'
                         order by rank limit 50) l),
    'me', (select jsonb_build_object('rank', rank, 'score', round(score), 'nights', nights,
                    'of', (select count(*) from dc_league where market_id = p_market and month = mon and kind = 'player'))
             from dc_league where market_id = p_market and month = mon and kind = 'player' and user_id = auth.uid()),
    'nights', case when adm then (
      select coalesce(jsonb_agg(jsonb_build_object('night_id', n.id, 'venue', v.name, 'date', n.local_date,
               'eligible', n.league_eligible, 'questions', n.scored_q, 'score', round(n.league_score), 'counted', n.league_counted,
               'why_not', case when n.parent_night_id is not null then 'rematch'
                               when coalesce(n.league_eligible, 0) < dc_cfg_market('dc_league_min_players', p_market)
                                 then 'fewer than ' || dc_cfg_market('dc_league_min_players', p_market) || ' eligible players' end,
               'top', (select jsonb_agg(jsonb_build_object('name', coalesce(trivia_label(p.user_id), 'Hidden player'), 'score', p.score,
                         'per_q', round(p.per_q)) order by p.per_q desc)
                         from (select * from dc_players where night_id = n.id and eligible and per_q is not null
                                order by per_q desc limit dc_cfg_market('dc_league_top_n', p_market)::int) p))
             order by n.local_date desc, n.id desc), '[]')
        from dc_nights n join venues v on v.id = n.venue_id
       where n.market_id = p_market and date_trunc('month', n.local_date)::date = mon and n.status = 'finished') end);
end $$;

create or replace function dc_finish(p_night bigint) returns void
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  cnt int;
  r record;
begin
  select * into n from dc_nights where id = p_night;
  -- Eligible: a confirmed check-in here on the night's local date, or confirmed from 6 hours
  -- before the start to the end (a night that runs past midnight). Staff never place.
  update dc_players p set
    is_admin = exists (select 1 from admins a where a.user_id = p.user_id),
    eligible = p.left_at is null and not exists (select 1 from admins a where a.user_id = p.user_id)
               and (checked_in_today(p.user_id, n.venue_id, n.starts_at)
                    or exists (select 1 from checkins c where c.user_id = p.user_id and c.venue_id = n.venue_id
                                 and c.status = 'confirmed'
                                 and c.confirmed_at between n.starts_at - interval '6 hours' and greatest(dc_now(), now()))),
    place = null
   where p.night_id = p_night;
  update dc_players p set place = rk.pl
    from (select user_id, row_number() over (order by score desc, fooled_total desc, joined_at, user_id) pl
            from dc_players where night_id = p_night and eligible) rk
   where p.night_id = p_night and p.user_id = rk.user_id;
  update dc_nights set winner_user_id = (select user_id from dc_players where night_id = p_night and place = 1)
   where id = p_night;
  for r in select user_id from dc_players where night_id = p_night and place <= 3 loop
    perform award_badges(r.user_id);
  end loop;

  -- Bill: non-staff players who wrote at least one fake. Settings come from the night's snapshot.
  select count(distinct f.user_id) into cnt
    from dc_fakes f join dc_night_questions nq on nq.id = f.nq_id
    join dc_players p on p.night_id = nq.night_id and p.user_id = f.user_id
   where nq.night_id = p_night and f.kind = 'player' and not p.is_admin;
  -- A rematch is free and isn't billed: its bill row is $0 with no players counted.
  if n.parent_night_id is not null then cnt := 0; end if;
  insert into dc_bills (night_id, player_count, rate_cents, free_under, cap_cents, no_charge, amount_cents)
  values (p_night, cnt, dc_set(n, 'dc_rate_cents'), dc_set(n, 'dc_free_under'), dc_set(n, 'dc_cap_cents'),
          n.no_charge or n.parent_night_id is not null,
          case when n.no_charge or n.parent_night_id is not null or cnt < dc_set(n, 'dc_free_under') then 0
               else least(cnt * dc_set(n, 'dc_rate_cents'), dc_set(n, 'dc_cap_cents')) end)
  on conflict (night_id) do nothing;

  update dc_nights set status = 'finished', phase = 'final', phase_ends_at = null, finished_at = dc_now()
   where id = p_night;
  perform dc_league_night(p_night);   -- city league: this night's scores and the month's standings
  -- Offer a rematch: allowed for this night, switched on, and the original night still has one left.
  if n.rematch_allowed and dc_set(n, 'dc_rematch_on') = 1
     and (select count(*) from dc_nights x where x.root_night_id = coalesce(n.root_night_id, n.id)) < dc_set(n, 'dc_rematch_max') then
    update dc_nights set rematch_state = 'voting',
           rematch_ends_at = dc_now() + (dc_set(n, 'dc_rematch_window_secs') * interval '1 second'),
           rematch_decide_at = dc_now() + ((dc_set(n, 'dc_rematch_window_secs') - dc_set(n, 'dc_rematch_decide_secs')) * interval '1 second'),
           phase_ends_at = dc_now() + ((dc_set(n, 'dc_rematch_window_secs') - dc_set(n, 'dc_rematch_decide_secs')) * interval '1 second')
     where id = p_night;
  end if;
end $$;

create or replace function dc_state(p_night bigint) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  n dc_nights;
  me dc_players;
  nq dc_night_questions;
  v venues;
  active boolean;
  res jsonb;
begin
  perform dc_touch(p_night);
  select * into n from dc_nights where id = p_night;
  if not found or not dc_visible(n) then return null; end if;
  select * into v from venues where id = n.venue_id;
  select * into me from dc_players where night_id = p_night and user_id = uid;
  select * into nq from dc_night_questions where id = n.current_nq_id;
  active := me.user_id is not null and nq.id is not null and me.joined_at <= nq.opened_at
            and uid is distinct from nq.subject_user_id;

  res := jsonb_build_object(
    'night_id', n.id, 'venue_id', n.venue_id, 'venue', v.name, 'starts_at', n.starts_at, 'mode', n.mode,
    'status', n.status, 'phase', n.phase, 'round', n.round_no, 'q', n.q_no,
    'ends_at', n.phase_ends_at, 'paused_remaining_ms', n.paused_remaining_ms, 'server_now', dc_now(),
    'room_code', case when (me.user_id is not null and me.left_at is null) or dc_can_manage(n.venue_id) then n.room_code end,
    'players', (select count(*) from dc_players where night_id = p_night and left_at is null),
    'joined', me.user_id is not null and me.left_at is null,
    'left', me.left_at is not null,
    'staff', dc_can_manage(n.venue_id),
    'tv_url', 'https://crackem-support.pages.dev/dc/?code=' || n.room_code,
    -- Their check-in here, so the game screen can confirm it once the dwell time is up.
    'checkin', (select jsonb_build_object('id', c.id, 'status', c.status,
                  'ready_at', c.dwell_from + dwell_minutes() * interval '1 minute')
                  from checkins c where me.user_id is not null and c.user_id = uid and c.venue_id = n.venue_id
                   and ((c.status = 'pending' and c.created_at > now() - interval '3 hours')
                        or (c.status = 'confirmed' and c.confirmed_at > n.starts_at - interval '6 hours'))
                 order by (c.status = 'confirmed') desc, c.created_at desc limit 1),
    'me', case when me.user_id is not null and me.left_at is null then jsonb_build_object(
            'score', me.score, 'place', me.place, 'eligible', me.eligible, 'name', dc_label(p_night, uid),
            'prompt_id', me.prompt_id, 'prompt_answer', me.prompt_answer, 'active', active,
            'photo', dc_photo(p_night, uid), 'photo_set', me.photo_path is not null,
            'subject', nq.subject_user_id is not null and uid = nq.subject_user_id) end);

  if n.phase in ('write', 'vote', 'reveal') and nq.id is not null then
    res := res || jsonb_build_object('question', jsonb_build_object(
      'id', nq.id, 'text', nq.question_text, 'multiplier', nq.multiplier,
      'about', case when nq.subject_user_id is not null then dc_first_name(nq.subject_user_id) end,
      'about_photo', case when nq.subject_user_id is not null then dc_photo(p_night, nq.subject_user_id) end));
  end if;
  if n.phase = 'write' and nq.id is not null then
    res := res || jsonb_build_object(
      'my_fake', (select display_text from dc_fakes where nq_id = nq.id and user_id = uid),
      'done', (select count(*) from dc_fakes f where f.nq_id = nq.id and f.kind = 'player'),
      'of', (select count(*) from dc_active(nq.id)));
  elsif n.phase = 'vote' and nq.id is not null then
    res := res || jsonb_build_object(
      'options', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'text', f.display_text) order by o.ord), '[]')
                    from dc_vote_sets s, unnest(s.options) with ordinality o(id, ord) join dc_fakes f on f.id = o.id
                   where s.nq_id = nq.id and s.user_id = uid and not f.hidden),
      'my_vote', (select fake_id from dc_votes where nq_id = nq.id and user_id = uid),
      'done', (select count(*) from dc_votes where nq_id = nq.id),
      'of', (select count(*) from dc_vote_sets where nq_id = nq.id));
  elsif n.phase = 'reveal' and nq.id is not null then
    res := res || jsonb_build_object(
      'reveal', dc_reveal(nq.id),
      'my_points', (select points from dc_points where nq_id = nq.id and user_id = uid),
      'my_vote', (select fake_id from dc_votes where nq_id = nq.id and user_id = uid));
  end if;
  if n.phase in ('break', 'final', 'reveal') or n.status in ('lobby', 'scheduled') then
    res := res || jsonb_build_object('leaderboard', dc_leaderboard(p_night, 10));
  end if;
  if n.phase in ('lobby', 'break') or n.status in ('lobby', 'scheduled') then
    res := res || jsonb_build_object('promo', n.promo_text,
      'optins', (select count(*) from dc_players where night_id = p_night and prompt_id is not null),
      'optin_goal', dc_set(n, 'dc_r3_min_optins'),
      'prompts', case when n.round_no < 3 then (select coalesce(jsonb_agg(jsonb_build_object('id', pr.id, 'text', replace(replace(replace(pr.prompt, '{name}''s', 'your'), '{name} has', 'you have'), '{name}', 'you')) order by pr.sort, pr.id), '[]')
                                                 from dc_prompts pr where pr.active
                                                  and not exists (select 1 from dc_players pp join dc_nights o on o.id = pp.night_id
                                                                   where pp.user_id = uid and pp.prompt_id = pr.id and o.id <> n.id
                                                                     and coalesce(o.root_night_id, o.id) = coalesce(n.root_night_id, n.id))) end,
      'rematch_of', n.parent_night_id, 'after_dark_requested', n.ad_requested);
  end if;
  if n.status = 'finished' then
    res := res || jsonb_build_object(
      'winner', dc_label(p_night, n.winner_user_id),
      'title', case when n.winner_user_id is not null then 'Best Liar at ' || v.name end,
      'top', (select coalesce(jsonb_agg(jsonb_build_object('place', place, 'name', dc_label(p_night, user_id), 'score', score) order by place), '[]')
                from dc_players where night_id = p_night and place <= 3),
      'best_lie', (select jsonb_build_object('text', f.display_text, 'fooled', x.n)
                     from dc_fakes f join lateral (select count(*) n from dc_votes vt where vt.fake_id = coalesce(f.merged_into, f.id)) x on true
                     join dc_night_questions q2 on q2.id = f.nq_id
                    where q2.night_id = p_night and f.user_id = uid and f.kind = 'player' and not f.hidden and x.n > 0
                    order by x.n desc, f.created_at limit 1),
      'badge_earned', me.place <= 3,
      -- City league: where this player stands this month (when the league is shown, or for staff).
      'league', (select jsonb_build_object('market', k.name, 'rank', l.rank,
                          'of', (select count(*) from dc_league o where o.market_id = l.market_id and o.month = l.month and o.kind = 'player'))
                   from dc_league l join markets k on k.id = l.market_id
                  where l.market_id = n.market_id and l.month = date_trunc('month', n.local_date)::date and l.kind = 'player'
                    and l.user_id = uid and n.parent_night_id is null
                    and (dc_league_visible(l.market_id, l.month) or is_admin())),
      'rematch', dc_rematch_info(n, uid));
  end if;
  return res;
end $$;

create or replace function dc_tv(p_code text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  v venues;
  nq dc_night_questions;
  res jsonb;
begin
  select * into n from dc_nights where room_code = upper(trim(p_code))
   order by (status in ('finished', 'cancelled')), starts_at desc limit 1;
  if not found then return null; end if;
  perform dc_touch(n.id);
  select * into n from dc_nights where id = n.id;
  select * into v from venues where id = n.venue_id;
  select * into nq from dc_night_questions where id = n.current_nq_id;
  res := jsonb_build_object('night_id', n.id, 'venue', v.name, 'venue_id', n.venue_id, 'room_code', n.room_code, 'starts_at', n.starts_at,
    'status', n.status, 'phase', n.phase, 'round', n.round_no, 'q', n.q_no, 'ends_at', n.phase_ends_at,
    'paused_remaining_ms', n.paused_remaining_ms, 'server_now', dc_now(), 'promo', n.promo_text,
    'players', (select count(*) from dc_players where night_id = n.id and left_at is null),
    'league', dc_league_brief(n.venue_id));
  if n.status in ('scheduled', 'lobby') then
    res := res || jsonb_build_object('names', (select coalesce(jsonb_agg(dc_label(n.id, user_id) order by joined_at), '[]')
                                                 from dc_players where night_id = n.id and left_at is null),
                                     'people', (select coalesce(jsonb_agg(jsonb_build_object('name', dc_label(n.id, user_id),
                                                   'photo', dc_photo(n.id, user_id)) order by joined_at), '[]')
                                                 from dc_players where night_id = n.id and left_at is null));
  end if;
  if n.phase in ('write', 'vote', 'reveal') and nq.id is not null then
    res := res || jsonb_build_object('question', nq.question_text, 'multiplier', nq.multiplier,
      'about', case when nq.subject_user_id is not null then dc_first_name(nq.subject_user_id) end,
      'about_photo', case when nq.subject_user_id is not null then dc_photo(n.id, nq.subject_user_id) end,
      'done', case n.phase when 'write' then (select count(*) from dc_fakes where nq_id = nq.id and kind = 'player')
                           when 'vote' then (select count(*) from dc_votes where nq_id = nq.id) end,
      'of', case n.phase when 'write' then (select count(*) from dc_active(nq.id))
                         when 'vote' then (select count(*) from dc_vote_sets where nq_id = nq.id) end);
  end if;
  if n.phase = 'reveal' and nq.id is not null then res := res || jsonb_build_object('reveal', dc_reveal(nq.id)); end if;
  if n.phase in ('break', 'final') then res := res || jsonb_build_object('leaderboard', dc_leaderboard(n.id, 10)); end if;
  if n.status = 'finished' then
    res := res || jsonb_build_object('top', (select coalesce(jsonb_agg(jsonb_build_object('place', place, 'name', dc_label(n.id, user_id), 'score', score) order by place), '[]')
                                               from dc_players where night_id = n.id and place <= 3),
                                     'title', case when n.winner_user_id is not null then 'Best Liar at ' || v.name end,
                                     'rematch', dc_rematch_info(n, null));
  end if;
  return res;
end $$;

create or replace function badge_counts(p_uid uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  with mine as (
    select distinct c.venue_id, v.market_id, coalesce(v.state, m.state) as state
      from checkins c join venues v on v.id = c.venue_id join markets m on m.id = v.market_id
     where c.user_id = p_uid and c.status = 'confirmed' and v.test_owner is null
  )
  select jsonb_build_object(
    -- Added a brewery, still active 7+ days later.
    'scout', (select count(*) from venues
               where added_by = p_uid and status = 'active' and test_owner is null
                 and created_at < now() - interval '7 days'),
    -- Updates that went live: applied, or a dogs/kids answer someone later agreed with.
    -- One per brewery per kind per 30 days, so repeat taps earn nothing.
    'fact', (select count(distinct (r.venue_id, r.kind, floor(extract(epoch from r.created_at) / 2592000)))
               from venue_reports r join venues v on v.id = r.venue_id
              where r.user_id = p_uid and v.test_owner is null
                and r.kind in ('hours_right', 'dogs', 'kids')
                and (r.outcome = 'applied'
                     or (r.kind in ('dogs', 'kids') and exists (
                           select 1 from venue_reports a where a.venue_id = r.venue_id and a.kind = r.kind
                              and a.value = r.value and a.outcome = 'applied')))),
    -- A closure report 30+ days old, never reopened, and the brewery is still not active.
    'heads', (select count(distinct r.venue_id) from venue_reports r join venues v on v.id = r.venue_id
               where r.user_id = p_uid and r.kind = 'closed' and r.reopened_at is null
                 and r.created_at < now() - interval '30 days'
                 and v.status <> 'active' and v.test_owner is null),
    -- Answered the after-check-in question (not "not sure", not the hours flag).
    'insider', (select count(distinct a.venue_id) from attribute_reports a join venues v on v.id = a.venue_id
                 where a.user_id = p_uid and a.value <> 'not_sure' and a.attribute not like 'hours%'
                   and v.test_owner is null),
    'explorer', (select count(*) from mine),
    -- Our real cities only (not the time-zone buckets or the test market), and a city with breweries.
    'city', (select count(*) from markets k
              where k.id not like 'us-%' and k.id <> 'test'
                and exists (select 1 from venues v where v.market_id = k.id and v.status = 'active' and v.test_owner is null)
                and not exists (select 1 from venues v where v.market_id = k.id and v.status = 'active'
                                   and v.test_owner is null
                                   and v.id not in (select venue_id from mine))),
    'road', (select count(distinct state) from mine where state is not null),
    'original', (select count(*) from profiles where id = p_uid and bubble_id is not null),
    'spin', (select count(distinct s.venue_id) from spin_results s join venues v on v.id = s.venue_id
              where s.user_id = p_uid and v.test_owner is null),
    'cityliar', (select count(*) from dc_league_months m where m.champion_user = p_uid and m.market_id <> 'test'),
    'straightface', (select count(*) from dc_players p join dc_nights n on n.id = p.night_id join venues v on v.id = n.venue_id
                      where p.user_id = p_uid and p.place between 1 and 3 and n.status = 'finished' and v.test_owner is null)
  );
$$;


-- Hourly: crown months that have ended (market time).
select cron.unschedule('dc-league-crown') where exists (select 1 from cron.job where jobname = 'dc-league-crown');
select cron.schedule('dc-league-crown', '7 * * * *', 'select public.dc_league_crown_due()');

revoke all on function dc_cfg_market(text, text), dc_league_refresh(text, date), dc_league_night(bigint), dc_league_visible(text, date),
  dc_league_month(text), dc_league_crown_due(), dc_league_reigning(text), dc_league_brief(text), dc_league_markets(),
  dc_league_standings(text, date) from public, anon, authenticated;
grant execute on function dc_league_markets(), dc_league_standings(text, date) to authenticated;
