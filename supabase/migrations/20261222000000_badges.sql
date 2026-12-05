-- Badges (Aubrey, Dec 5). Cosmetic only: a badge unlocks nothing. Everyone signed in can earn them
-- (not Plus-gated: Plus is sold outside in-app purchase because it only unlocks in-person perks).
--
-- Rules: only accepted work counts; nothing counts drinks, visits per week or speed; test breweries
-- never count; once earned a badge is never taken back.
-- Badges are awarded lazily: my_badges() / new_badges() recount for the person asking. No triggers
-- on check-ins and no nightly job, so a badge bug can never block a check-in.
-- Your title (Newcomer .. Trailblazer) comes from the Explorer count (different breweries).
-- Copy lives in the badges table, so another brand can swap names without an app update.

create table if not exists badges (
  key         text primary key,
  name        text not null,
  blurb       text not null,              -- how to earn it
  unit        text not null,              -- what the count counts, for "3 of 5 <unit>"
  levels      int[] not null,             -- thresholds; one entry = a single-level badge
  flag        text,                       -- shown only while this flag is on for the person
  sort        int not null default 0,
  active      boolean not null default true
);
alter table badges enable row level security;
drop policy if exists "read badges" on badges;
create policy "read badges" on badges for select using (true);

create table if not exists user_badges (
  user_id     uuid not null references auth.users(id) on delete cascade,
  badge_key   text not null references badges(key) on delete cascade,
  level       int not null,
  earned_at   timestamptz not null default now(),   -- first level
  level_at    timestamptz not null default now(),   -- latest level
  seen_at     timestamptz,                          -- null = not shown to them yet
  primary key (user_id, badge_key)
);
alter table user_badges enable row level security;
drop policy if exists "own badges" on user_badges;
create policy "own badges" on user_badges for select using (user_id = auth.uid());

insert into badges (key, name, blurb, unit, levels, flag, sort, active) values
  ('scout',    'Scout',        'Add a brewery that’s still listed a week later.',                  'breweries added',   '{1,3,10}',    null, 10, true),
  ('fact',     'Fact Checker', 'Suggest updates that go live: hours confirmed, dogs or kids info others agree with.', 'updates live', '{3,10,25}', null, 20, true),
  ('heads',    'Heads Up',     'Report a closure that turns out to be right.',                       'closures confirmed','{1}',         null, 30, true),
  ('insider',  'Insider',      'Answer the quick question after a check-in at different breweries.', 'breweries answered','{5,15,40}',   null, 40, true),
  ('explorer', 'Explorer',     'Check in at different breweries. Going back to a favourite doesn’t add to it.', 'breweries', '{5,15,30,60}', null, 50, true),
  ('city',     'City Closer',  'Check in at every brewery in one of our cities.',                    'cities finished',   '{1,2,3}',     null, 60, true),
  ('road',     'Road Tripper', 'Check in at breweries in different states.',                         'states',            '{3,5,10}',    null, 70, true),
  ('original', 'Original',     'Had a Crackem account before the new app.',                          'account',           '{1}',         null, 80, true),
  ('spin',     'Spin Regular', 'Spin on Spin Day at different breweries.',                           'breweries spun',    '{4}',  'spin_day', 90, false)
on conflict (key) do nothing;

insert into flags (key, enabled, note) values
  ('badges', false, 'Badges on the You tab; on for testers via flag_users')
on conflict (key) do nothing;
-- Staff see it first. For the beta: update flags set enabled = true where key = 'badges';
insert into flag_users (key, user_id) select 'badges', user_id from admins on conflict do nothing;

-- Titles from the Explorer count. Kept in SQL (not the app) so copy changes need no app update.
create or replace function badge_title(p_n int) returns text
language sql immutable as $$
  select case when p_n >= 60 then 'Trailblazer' when p_n >= 30 then 'Explorer' when p_n >= 15 then 'Regular'
              when p_n >= 5 then 'Local' when p_n >= 1 then 'Newcomer' end;
$$;

-- Every badge's count for one person. Internal: security definer, not callable by the app.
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
              where s.user_id = p_uid and v.test_owner is null)
  );
$$;
revoke execute on function badge_counts(uuid) from public, anon, authenticated;

-- Raise levels to match the counts. Never lowers one. Returns the counts.
create or replace function award_badges(p_uid uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  n jsonb := badge_counts(p_uid);
  b badges;
  lv int;
begin
  for b in select * from badges where active loop
    lv := (select count(*) from unnest(b.levels) t where t <= coalesce((n->>b.key)::int, 0));
    if lv > 0 then
      insert into user_badges (user_id, badge_key, level) values (p_uid, b.key, lv)
      on conflict (user_id, badge_key) do update
        set level = excluded.level, level_at = now(), seen_at = null
        where user_badges.level < excluded.level;
    end if;
  end loop;
  return n;
end;
$$;
revoke execute on function award_badges(uuid) from public, anon, authenticated;

-- The badges page and the You tab row. null when badges are off for this person.
create or replace function my_badges() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  n jsonb;
begin
  if uid is null or not flag_on('badges') then return null; end if;
  n := award_badges(uid);
  return jsonb_build_object(
    'title', badge_title((n->>'explorer')::int),
    'breweries', (n->>'explorer')::int,
    'earned', (select count(*) from user_badges u join badges b on b.key = u.badge_key
                where u.user_id = uid and b.active and (b.flag is null or flag_on(b.flag))),
    'total', (select count(*) from badges b where b.active and (b.flag is null or flag_on(b.flag))),
    'badges', coalesce((select jsonb_agg(jsonb_build_object(
        'key', b.key, 'name', b.name, 'blurb', b.blurb, 'unit', b.unit, 'levels', to_jsonb(b.levels),
        -- A count can drop (a city adds a brewery); never show less than the level already earned.
        'count', greatest(coalesce((n->>b.key)::int, 0), coalesce(b.levels[u.level], 0)), 'level', coalesce(u.level, 0),
        'earned_at', u.earned_at, 'level_at', u.level_at, 'new', u.level is not null and u.seen_at is null)
        order by u.level_at desc nulls last, b.sort)
      from badges b left join user_badges u on u.badge_key = b.key and u.user_id = uid
     where b.active and (b.flag is null or flag_on(b.flag))), '[]'::jsonb));
end;
$$;
grant execute on function my_badges() to authenticated;

-- After a check-in: badges just earned or raised (seen_at null, in the last day), marked seen.
-- Older unseen ones stay marked "new" on the badges page instead of popping up here.
create or replace function new_badges() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  res jsonb;
begin
  if uid is null or not flag_on('badges') then return '[]'::jsonb; end if;
  perform award_badges(uid);
  select coalesce(jsonb_agg(jsonb_build_object('key', b.key, 'name', b.name, 'level', u.level,
                                               'levels', jsonb_array_length(to_jsonb(b.levels)))
                            order by b.sort), '[]'::jsonb) into res
    from user_badges u join badges b on b.key = u.badge_key
   where u.user_id = uid and u.seen_at is null and u.level_at > now() - interval '1 day'
     and b.active and (b.flag is null or flag_on(b.flag));
  update user_badges u set seen_at = now()
    from badges b where b.key = u.badge_key and u.user_id = uid and u.seen_at is null
     and u.level_at > now() - interval '1 day';
  return res;
end;
$$;
grant execute on function new_badges() to authenticated;

-- The badges page has been looked at.
create or replace function mark_badges_seen() returns void
language sql security definer set search_path = public as $$
  update user_badges set seen_at = now() where user_id = auth.uid() and seen_at is null;
$$;
grant execute on function mark_badges_seen() to authenticated;
