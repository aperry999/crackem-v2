-- Website backfill (Aubrey, Dec 6): every night pipeline/venue_backfill.py reads a few hundred
-- Listed breweries' own websites (Florida first, then the ones checked longest ago) for hours,
-- menu and tap list links, the public email, the logo and group fit (kids, dogs, food, drinks).
-- Nightly-city registry venues are left to the nightly readers. Signs a brewery may be gone
-- (dead site, "permanently closed", a parked or taken-over domain) go to venue_site_flags for
-- Aubrey to review; nothing is closed automatically.

alter table venues add column if not exists site_checked_at timestamptz;   -- last backfill visit
alter table venues add column if not exists site_check jsonb;              -- what that visit found
create index if not exists venues_site_backfill_idx on venues (site_checked_at nulls first)
  where status = 'active' and market_id like 'us-%';

create table if not exists venue_site_flags (
  id           bigint generated always as identity primary key,
  venue_id     text not null references venues(id) on delete cascade,
  kind         text not null check (kind in ('unreachable', 'closed', 'parked_domain', 'other_business')),
  detail       text,                    -- the words or error behind the flag
  url          text,
  flagged_at   timestamptz not null default now(),
  resolved_at  timestamptz,
  resolution   text                     -- closed | kept | fixed_website ...
);
create unique index if not exists venue_site_flags_open_idx on venue_site_flags (venue_id, kind) where resolved_at is null;
alter table venue_site_flags enable row level security;
drop policy if exists "admins read site flags" on venue_site_flags;
create policy "admins read site flags" on venue_site_flags for select using (is_admin());

-- The next batch: Listed, active, with a website; p_first_state first, then never checked,
-- then checked longest ago. Not checked again within p_min_days.
create or replace function backfill_batch(p_limit int, p_first_state text default null, p_min_days int default 30)
returns table (id text, name text, address text, town text, state text, website text,
               hours_source text, admin_email_source text, group_fit jsonb, site_check jsonb, siblings text[])
language sql stable security definer set search_path = public as $$
  select v.id, v.name, v.address, v.town, v.state, v.website, v.hours_source, v.admin_email_source,
         v.group_fit, v.site_check,
         array(select o.name from venues o where o.id <> v.id and o.status = 'active'
                 and lower(rtrim(o.website, '/')) = lower(rtrim(v.website, '/')) limit 5)
    from venues v
   where v.status = 'active' and v.market_id like 'us-%' and coalesce(v.website, '') <> ''
     and (v.site_checked_at is null or v.site_checked_at < now() - make_interval(days => p_min_days))
   order by (v.state is not distinct from p_first_state) desc, v.site_checked_at nulls first, v.id
   limit p_limit;
$$;
revoke execute on function backfill_batch(int, text, int) from public, anon, authenticated;

-- One visit's results. p_rows: [{id, reachable, hours?, menu?, taps?, email?, email_source?,
-- fit?: {key: {value, ...}}, check: {...}, flags?: [{kind, detail, url}]}]
--   hours: written unless the brewery or Crackem set them; a reachable site that no longer
--          posts hours clears website hours (unknown beats stale); an unreachable one keeps them.
--   menu/taps: replaced when found, kept otherwise.
--   email: never replaces one the brewery gave us.
--   fit: merged into group_fit with source 'website' (visitor and staff answers still win,
--        through community_fit).
create or replace function backfill_save(p_rows jsonb)
returns int
language plpgsql security definer set search_path = public as $$
declare r jsonb; n int := 0; f jsonb;
begin
  for r in select * from jsonb_array_elements(p_rows) loop
    update venues v set
      hours = case when v.hours_source in ('brewery', 'crackem') then v.hours
                   when jsonb_typeof(r->'hours') = 'object' then r->'hours'
                   when (r->>'reachable')::boolean and v.hours_source = 'website' then null
                   else v.hours end,
      hours_source = case when v.hours_source in ('brewery', 'crackem') then v.hours_source
                          when jsonb_typeof(r->'hours') = 'object' then 'website'
                          when (r->>'reachable')::boolean and v.hours_source = 'website' then null
                          else v.hours_source end,
      menu_url = coalesce(nullif(r->>'menu', ''), v.menu_url),
      taps_url = coalesce(nullif(r->>'taps', ''), v.taps_url),
      admin_email = case when v.admin_email_source = 'brewery' or coalesce(r->>'email', '') = '' then v.admin_email
                         else lower(r->>'email') end,
      admin_email_source = case when v.admin_email_source = 'brewery' or coalesce(r->>'email', '') = '' then v.admin_email_source
                                else r->>'email_source' end,
      group_fit = case when jsonb_typeof(r->'fit') = 'object' then coalesce(v.group_fit, '{}'::jsonb) || (r->'fit')
                       else v.group_fit end,
      group_fit_at = case when jsonb_typeof(r->'fit') = 'object' and r->'fit' <> '{}'::jsonb then now() else v.group_fit_at end,
      site_checked_at = now(),
      site_check = r->'check',
      updated_at = now()
    where v.id = r->>'id';
    if found then n := n + 1; end if;
    for f in select * from jsonb_array_elements(coalesce(r->'flags', '[]'::jsonb)) loop
      insert into venue_site_flags (venue_id, kind, detail, url)
      values (r->>'id', f->>'kind', left(f->>'detail', 500), f->>'url')
      on conflict (venue_id, kind) where resolved_at is null
      do update set detail = excluded.detail, url = excluded.url;
    end loop;
  end loop;
  return n;
end;
$$;
revoke execute on function backfill_save(jsonb) from public, anon, authenticated;
