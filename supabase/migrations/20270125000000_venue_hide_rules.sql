-- Automatic closed-venue rules (Aubrey's spec, Dec 18). NOT APPLIED until Aubrey approves.
--
-- apply_hide_rules() hides active Listed Overture venues whose own evidence says they're gone,
-- the same way the Dec 18 hand-run SQL did:
--   overrides = {"status": "auto_hidden", "hidden_rule": <rule>, "hidden_at": "YYYY-MM-DD"}
-- (the venues_apply_overrides trigger copies overrides.status onto status, so an Overture import
-- can't bring it back). It runs at the end of every website backfill and every Overture import.
-- Flag auto_hide_venues (off) keeps it a preview: nothing is written, the email lists what it
-- would have done. Undo for one rule on one date is in the pull request.

-- New site flag kinds (every existing kind kept).
alter table venue_site_flags drop constraint if exists venue_site_flags_kind_check;
alter table venue_site_flags add constraint venue_site_flags_kind_check check (kind in
  ('unreachable', 'closed', 'parked_domain', 'other_business', 'ig_guess', 'gambling_site', 'moved', 'closed_unclear'));

-- Open "closed" flags from before closed_notice existed (one yes/no for "closed for good") can be
-- another location, a move or an old temporary closure: Half Full's OG taproom, Chattabrewchee's
-- move to Columbus, Wolf Tree's South Beach taproom, Pacific Brewing's 2020 closure. Those four
-- were still open and active on Dec 18. They become closed_unclear (review, never automatic); the
-- next read of the site under the new prompt can raise a real "closed" again.
update venue_site_flags f set kind = 'closed_unclear'
  from venues v
 where v.id = f.venue_id and f.kind = 'closed' and f.resolved_at is null and v.status = 'active'
   and not coalesce(v.site_check, '{}'::jsonb) ? 'closed_notice'
   and not exists (select 1 from venue_site_flags o where o.venue_id = f.venue_id and o.kind = 'closed_unclear'
                     and o.resolved_at is null);

-- Flags behind the Dec 18 hand-run hides are done with.
update venue_site_flags f set resolved_at = now(), resolution = 'auto_hidden'
  from venues v
 where v.id = f.venue_id and f.resolved_at is null and v.status = 'auto_hidden'
   and f.kind = case v.overrides->>'hidden_rule' when 'site_says_closed' then 'closed' when 'parked_domain' then 'parked_domain'
                                                  when 'gambling_site' then 'other_business' end;

insert into flags (key, enabled, note)
values ('auto_hide_venues', false, 'Nightly closed-venue rules write (on) or only preview by email (off)')
on conflict (key) do nothing;

-- ---------------------------------------------------------------- website backfill queue
-- Order: venues whose earlier read came back nearly empty (re-read with the browser fallback),
-- then never-checked, then the ones checked longest ago. Healthy sites come back after
-- p_min_days (90 now that the first pass is under way); a counted failure after 7 days, so a
-- dead site can reach its second counted failure.
-- An earlier read that found nothing at all, from before the browser fallback existed.
create or replace function backfill_thin_read(c jsonb) returns boolean
language sql immutable as $$
  select coalesce(c ? 'final' and not c ? 'rendered'
     and coalesce(jsonb_array_length(case when jsonb_typeof(c->'fit') = 'array' then c->'fit' end), 0) = 0
     and not coalesce((c->>'menu')::boolean, false) and not coalesce((c->>'taps')::boolean, false)
     and not coalesce((c->>'email')::boolean, false) and not coalesce((c->>'hours')::boolean, false)
     and coalesce(c->>'instagram', '') = '', false);
$$;

drop function if exists backfill_batch(int, text, int);
create or replace function backfill_batch(p_limit int, p_first_state text default null, p_min_days int default 90)
returns table (id text, name text, address text, town text, state text, website text, hours_source text,
               admin_email_source text, group_fit jsonb, site_check jsonb, siblings text[],
               site_checked_at timestamptz, instagram_handle text)
language sql stable security definer set search_path = public as $$
  select v.id, v.name, v.address, v.town, v.state, v.website, v.hours_source, v.admin_email_source,
         v.group_fit, v.site_check,
         array(select o.name from venues o where o.id <> v.id and o.status = 'active'
                 and lower(rtrim(o.website, '/')) = lower(rtrim(v.website, '/')) limit 5),
         v.site_checked_at, v.instagram_handle
    from venues v
   where v.status = 'active' and v.market_id like 'us-%' and coalesce(v.website, '') <> ''
     and (v.site_checked_at is null
          or v.site_checked_at < now() - make_interval(days => p_min_days)
          or backfill_thin_read(v.site_check)
          or (v.site_check ? 'error' and coalesce(v.site_check->>'counted', 'true') = 'true'
              and v.site_checked_at < now() - interval '7 days'))
   order by backfill_thin_read(v.site_check) desc, (v.state is not distinct from p_first_state) desc,
            v.site_checked_at nulls first, v.id
   limit p_limit;
$$;
revoke execute on function backfill_batch(int, text, int) from public, anon, authenticated;

-- Same as before, except a row with "keep": true (the page text hadn't changed, or it was still
-- nearly empty after the browser) leaves hours and fit exactly as they are.
create or replace function backfill_save(p_rows jsonb)
returns integer
language plpgsql security definer set search_path = public as $$
declare r jsonb; n int := 0; f jsonb; keep boolean;
begin
  for r in select * from jsonb_array_elements(p_rows) loop
    keep := coalesce((r->>'keep')::boolean, false);
    update venues v set
      hours = case when v.hours_source in ('brewery', 'crackem') or keep then v.hours
                   when jsonb_typeof(r->'hours') = 'object' then r->'hours'
                   when (r->>'reachable')::boolean and v.hours_source = 'website' then null
                   else v.hours end,
      hours_source = case when v.hours_source in ('brewery', 'crackem') or keep then v.hours_source
                          when jsonb_typeof(r->'hours') = 'object' then 'website'
                          when (r->>'reachable')::boolean and v.hours_source = 'website' then null
                          else v.hours_source end,
      instagram_handle = coalesce(nullif(v.instagram_handle, ''), nullif(lower(r->>'instagram'), '')),
      menu_url = coalesce(nullif(r->>'menu', ''), v.menu_url),
      taps_url = coalesce(nullif(r->>'taps', ''), v.taps_url),
      admin_email = case when v.admin_email_source = 'brewery' or coalesce(r->>'email', '') = '' then v.admin_email
                         else lower(r->>'email') end,
      admin_email_source = case when v.admin_email_source = 'brewery' or coalesce(r->>'email', '') = '' then v.admin_email_source
                                else r->>'email_source' end,
      group_fit = case when not keep and jsonb_typeof(r->'fit') = 'object' then coalesce(v.group_fit, '{}'::jsonb) || (r->'fit')
                       else v.group_fit end,
      group_fit_at = case when not keep and jsonb_typeof(r->'fit') = 'object' and r->'fit' <> '{}'::jsonb then now() else v.group_fit_at end,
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

-- ---------------------------------------------------------------- the rules

-- Every venue a rule would hide now: (id, rule, evidence, url). First matching rule wins.
-- Never hidden automatically: not an Overture venue, a person's or test venue, not Listed, ever
-- checked in or arrived at, an upcoming event, brewery-given email or hours, Crackem-set hours, a
-- person's status decision in overrides, or reopened before. Set-based so it stays well inside the
-- API statement timeout across ~12,000 active venues.
create or replace function hide_candidates()
returns table (id text, rule text, evidence text, url text)
language sql stable security definer set search_path = public as $$
  with f as (
    select distinct on (venue_id) venue_id, kind, detail, url from venue_site_flags
     where resolved_at is null and kind in ('closed', 'gambling_site', 'parked_domain')
     order by venue_id, case kind when 'closed' then 1 when 'gambling_site' then 2 else 3 end, flagged_at desc
  ), c as (
    select v.id,
      case when f.kind = 'closed' then 'site_says_closed'
           when f.kind in ('gambling_site', 'parked_domain') then f.kind
           when coalesce(v.instagram_handle, '') = '' and coalesce(v.website, '') <> ''
                and coalesce((v.site_check->>'counted_fails')::int, 0) >= 2
                and (v.site_check->>'last_failed_at')::date - (v.site_check->>'first_failed_at')::date >= 7
             then 'site_unreachable'
           when coalesce(v.website, '') = '' and coalesce(v.instagram_handle, '') = '' then 'no_website_no_instagram'
      end rule,
      case when f.kind is not null then f.detail
           when coalesce(v.website, '') = '' then 'no website and no Instagram on file'
           else coalesce(v.site_check->>'error', 'site failed') || ' (failed ' || coalesce(v.site_check->>'first_failed_at', '?')
                || ' and ' || coalesce(v.site_check->>'last_failed_at', '?') || ')' end evidence,
      coalesce(f.url, v.site_check->>'url', v.website) url
    from venues v left join f on f.venue_id = v.id
    where v.status = 'active' and v.id like 'ov-%' and v.test_owner is null and v.added_by is null
      and v.tier = 'listed' and not (coalesce(v.overrides, '{}'::jsonb) ? 'status') and v.reopened_at is null
      and v.admin_email_source is distinct from 'brewery'
      and v.hours_source is distinct from 'brewery' and v.hours_source is distinct from 'crackem'
      and not exists (select 1 from checkins x where x.venue_id = v.id)
      and not exists (select 1 from arrivals x where x.venue_id = v.id)
      and not exists (select 1 from events e where e.venue_id = v.id and e.gone_at is null
                        and (e.is_weekly or coalesce(e.event_date, e.starts_at::date) >= current_date))
  )
  select id, rule, left(evidence, 300), url from c where rule is not null order by id;
$$;

create or replace function hide_rule_item(v venues, p_rule text, p_evidence text, p_url text) returns jsonb
language sql stable as $$
  select jsonb_build_object('id', v.id, 'name', v.name, 'town', v.town, 'state', v.state,
                            'rule', p_rule, 'evidence', left(p_evidence, 300), 'url', p_url);
$$;

-- p_dry_run, or the auto_hide_venues flag off: write nothing, report what would happen.
-- Over p_max matches: hide none, report them. Safe to run twice.
create or replace function apply_hide_rules(p_dry_run boolean default true, p_max int default 300)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  live boolean := not p_dry_run and coalesce((select enabled from flags where key = 'auto_hide_venues'), false);
  today text := to_char((now() at time zone 'America/New_York')::date, 'YYYY-MM-DD');
  hide jsonb := '[]'; back jsonb := '[]'; review jsonb; review_total int; over boolean;
  v venues;
begin
  -- Venues to hide.
  select coalesce(jsonb_agg(hide_rule_item(x, h.rule, h.evidence, h.url) order by x.id), '[]') into hide
    from hide_candidates() h join venues x on x.id = h.id;
  over := jsonb_array_length(hide) > p_max;

  -- Hidden only for having no website or Instagram, and an import has since given it one.
  for v in select * from venues where status = 'auto_hidden'
             and overrides->>'hidden_rule' = 'no_website_no_instagram'
             and (coalesce(website, '') <> '' or coalesce(instagram_handle, '') <> '') order by id loop
    back := back || hide_rule_item(v, 'no_website_no_instagram',
      'now has ' || case when coalesce(v.website, '') <> '' then 'website ' || v.website
                         else 'Instagram @' || v.instagram_handle end, v.website);
  end loop;

  if live and not over then
    update venues set overrides = coalesce(overrides, '{}'::jsonb) || jsonb_build_object(
             'status', 'auto_hidden', 'hidden_rule', h->>'rule', 'hidden_at', today), updated_at = now()
      from jsonb_array_elements(hide) h where venues.id = h->>'id';
    update venue_site_flags f set resolved_at = now(), resolution = 'auto_hidden'
      from jsonb_array_elements(hide) h
     where f.venue_id = h->>'id' and f.resolved_at is null
       and f.kind = case h->>'rule' when 'site_says_closed' then 'closed' when 'gambling_site' then 'gambling_site'
                                    when 'parked_domain' then 'parked_domain' when 'site_unreachable' then 'unreachable' end;
  end if;
  if live then
    update venues set overrides = overrides - 'status' - 'hidden_rule' - 'hidden_at', status = 'active', updated_at = now()
      from jsonb_array_elements(back) b where venues.id = b->>'id';
  end if;

  -- For a person to decide (never automatic): new in the last day, plus the open total.
  with q as (
    select f.venue_id, f.kind, f.detail, f.url, f.flagged_at from venue_site_flags f join venues y on y.id = f.venue_id
     where f.resolved_at is null and y.status = 'active'
       and (f.kind in ('other_business', 'moved', 'closed_unclear')
            or (f.kind = 'unreachable' and coalesce(y.instagram_handle, '') <> '')))
  select count(*), coalesce(jsonb_agg(hide_rule_item(x, q.kind, q.detail, q.url) order by q.flagged_at desc)
                              filter (where q.flagged_at > now() - interval '26 hours'), '[]')
    into review_total, review from q join venues x on x.id = q.venue_id;

  return jsonb_build_object(
    'mode', case when live then 'live' else 'preview' end, 'over_limit', over, 'max', p_max,
    'hidden', case when live and not over then hide else '[]'::jsonb end,
    'would_hide', case when live and not over then '[]'::jsonb else hide end,
    'restored', case when live then back else '[]'::jsonb end,
    'would_restore', case when live then '[]'::jsonb else back end,
    'review', review, 'review_total', review_total,
    'unchecked', (select count(*) from venues where status = 'active' and market_id like 'us-%'
                    and coalesce(website, '') <> '' and site_checked_at is null));
end;
$$;
revoke execute on function apply_hide_rules(boolean, int) from public, anon, authenticated;
revoke execute on function hide_candidates() from public, anon, authenticated;
grant execute on function apply_hide_rules(boolean, int) to service_role;

-- ---------------------------------------------------------------- bringing venues back
-- Someone adding a brewery we hid automatically brings that one back (no duplicate), marks it
-- reopened (so the rules never hide it again) and emails Aubrey. Otherwise unchanged.
create or replace function add_venue(p_name text, p_lat double precision, p_lon double precision,
                                     p_address text default null, p_town text default null,
                                     p_website text default null, p_osm text default null)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  here geography := st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography;
  nm text := left(trim(p_name), 80);
  ex venues;
  mkt text;
  vid text;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if length(nm) < 2 or p_lat is null or p_lon is null then raise exception 'name and location needed'; end if;
  if (select count(*) from venues where added_by = uid and created_at > now() - interval '1 day') >= 3 then
    return jsonb_build_object('ok', false, 'reason', 'too_many');
  end if;
  select * into ex from venues v
   where v.status in ('active', 'city_guide', 'auto_hidden') and v.location is not null and v.test_owner is null
     and (st_dwithin(v.location, here, 60)
          or (st_dwithin(v.location, here, 300)
              and lower(split_part(v.name, ' ', 1)) = lower(split_part(nm, ' ', 1))))
   order by (v.status = 'auto_hidden'), st_distance(v.location, here) limit 1;
  if found then
    -- A brewery we had but kept off the list (inside a city guide): someone wants it, show it.
    if ex.status = 'city_guide' then
      update venues set status = 'active', added_by = coalesce(added_by, uid), updated_at = now() where id = ex.id;
    elsif ex.status = 'auto_hidden' then
      update venues set overrides = overrides - 'status' - 'hidden_rule' - 'hidden_at', status = 'active',
                        reopened_at = now(), updated_at = now()
       where id = ex.id;
      perform email_aubrey('Crackem: hidden brewery brought back: ' || ex.name,
        'A Crackem user added ' || nm || ', which matched ' || ex.name || ' (' || coalesce(ex.town, '') || ' '
        || coalesce(ex.state, '') || '), hidden automatically by the rule ' || coalesce(ex.overrides->>'hidden_rule', '?')
        || ' on ' || coalesce(ex.overrides->>'hidden_at', '?') || '.' || chr(10) || chr(10)
        || 'It is active again and marked reopened, so the rules will not hide it again.' || chr(10)
        || 'Id ' || ex.id);
    end if;
    return jsonb_build_object('ok', true, 'venue_id', ex.id, 'existing', true, 'name', ex.name);
  end if;

  select m.id into mkt from markets m
   where m.center is not null and st_dwithin(m.center, here, 60 * 1609.34)
   order by st_distance(m.center, here) limit 1;
  if mkt is null then
    if p_lat between 18 and 23 and p_lon between -161 and -154 then mkt := 'us-hawaii';
    elsif p_lat between 51 and 72 and p_lon < -129 then mkt := 'us-alaska';
    elsif p_lat between 24 and 50 and p_lon between -125 and -66 then
      mkt := case when p_lon > -87 then 'us-eastern' when p_lon > -101.5 then 'us-central'
                  when p_lat between 31.3 and 37 and p_lon between -114.8 and -109 then 'us-arizona'
                  when p_lon > -114.5 then 'us-mountain' else 'us-pacific' end;
    else
      return jsonb_build_object('ok', false, 'reason', 'outside_area');
    end if;
  end if;

  vid := 'u-' || substr(md5(gen_random_uuid()::text), 1, 16);
  insert into venues (id, market_id, name, status, tier, address, town, website, location, added_by)
  values (vid, mkt, nm, 'active', 'listed', nullif(left(trim(p_address), 200), ''), nullif(left(trim(p_town), 80), ''),
          case when p_website ~* '^https?://' then left(p_website, 300) end, here, uid);
  insert into venue_page_requests (venue_id) values (vid) on conflict do nothing;
  return jsonb_build_object('ok', true, 'venue_id', vid, 'existing', false, 'name', nm);
end;
$$;
