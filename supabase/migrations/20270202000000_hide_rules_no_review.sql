-- Brings the repo in line with changes Aubrey made directly in Supabase on Dec 27, 2026.
-- Already live (Supabase migrations email_aubrey_no_click_tracking and hide_rules_no_review):
-- each function below is copied from the live database with pg_get_functiondef. Don't apply it
-- to production again; it's here so a fresh database matches production.
--
-- 1. email_aubrey: SendGrid click and open tracking off (the tracking links didn't load).
--    email_aubrey_csv the same (Aubrey, Dec 28; live migration email_aubrey_csv_no_click_tracking).
-- 2. Hide rules: Aubrey doesn't review venues; community re-adds undo mistakes.
--    - hide_candidates also hides other_business, moved and closed_unclear flags, and unreachable
--      flags when the venue has an Instagram handle.
--    - New rule 'duplicate': an eligible ov- venue within 75 m of another active venue with the
--      same first name word (a leading "The" ignored) is hidden; the one with the higher
--      venue_info_score is kept, ties keep the lower id. A venue with an open closed, gambling,
--      parked, unclear, moved or other-business flag can't be the one kept.
--    - apply_hide_rules ignores p_max (no nightly cap; over_limit is always false). Hiding a venue
--      resolves all its open flags except ig_guess.
--    - The auto_hide_venues flag is on.


-- 1. Email without SendGrid tracking ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.email_aubrey(p_subject text, p_body text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare k text;
begin
  select decrypted_secret into k from vault.decrypted_secrets where name = 'sendgrid_api_key';
  if k is null then return; end if;                      -- no key yet: nothing sent, nothing fails
  perform net.http_post(
    url := 'https://api.sendgrid.com/v3/mail/send',
    headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Content-Type', 'application/json'),
    body := jsonb_build_object(
      'personalizations', jsonb_build_array(jsonb_build_object('to', jsonb_build_array(jsonb_build_object('email', 'aperry@crackem.beer')))),
      'from', jsonb_build_object('email', 'alerts@whatscrackin.us', 'name', 'Crackem app'),
      'subject', p_subject,
      'content', jsonb_build_array(jsonb_build_object('type', 'text/plain', 'value', p_body)),
      -- Aubrey, Dec 27: SendGrid's click-tracking links didn't load; show real addresses.
      'tracking_settings', jsonb_build_object(
        'click_tracking', jsonb_build_object('enable', false, 'enable_text', false),
        'open_tracking', jsonb_build_object('enable', false))));
exception when others then
  raise warning 'email_aubrey failed: %', sqlerrm;        -- an email problem never blocks the app
end;
$function$;

CREATE OR REPLACE FUNCTION public.email_aubrey_csv(p_subject text, p_body text, p_filename text, p_csv text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare k text;
begin
  select decrypted_secret into k from vault.decrypted_secrets where name = 'sendgrid_api_key';
  if k is null then return; end if;
  perform net.http_post(
    url := 'https://api.sendgrid.com/v3/mail/send',
    headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Content-Type', 'application/json'),
    body := jsonb_build_object(
      'personalizations', jsonb_build_array(jsonb_build_object('to', jsonb_build_array(jsonb_build_object('email', 'aperry@crackem.beer')))),
      'from', jsonb_build_object('email', 'alerts@whatscrackin.us', 'name', 'Crackem app'),
      'subject', p_subject,
      'content', jsonb_build_array(jsonb_build_object('type', 'text/plain', 'value', p_body)),
      'attachments', jsonb_build_array(jsonb_build_object(
        'content', translate(encode(convert_to(p_csv, 'UTF8'), 'base64'), E'\n', ''),
        'type', 'text/csv', 'filename', p_filename, 'disposition', 'attachment')),
      -- Aubrey, Dec 28: same as email_aubrey, no SendGrid click or open tracking.
      'tracking_settings', jsonb_build_object(
        'click_tracking', jsonb_build_object('enable', false, 'enable_text', false),
        'open_tracking', jsonb_build_object('enable', false))));
exception when others then
  raise warning 'email_aubrey_csv failed: %', sqlerrm;
end;
$function$;

-- 2. Hide rules ----------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.venue_first_word(p_name text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select regexp_replace(lower(split_part(regexp_replace(trim(coalesce(p_name, '')), '^the\s+', '', 'i'), ' ', 1)), '[^a-z0-9]', '', 'g');
$function$;

CREATE OR REPLACE FUNCTION public.venue_info_score(v venues)
 RETURNS integer
 LANGUAGE sql
 STABLE
AS $function$
  select (case when v.id not like 'ov-%' then 100 else 0 end)
       + (case when exists (select 1 from checkins c where c.venue_id = v.id) then 50 else 0 end)
       + (case when v.hours is not null and v.hours::text not in ('{}', 'null') then 8 else 0 end)
       + (case when coalesce(v.instagram_handle, '') <> '' then 4 else 0 end)
       + (case when coalesce(v.website, '') <> '' then 2 else 0 end)
       + (case when v.site_check->>'final' is not null then 1 else 0 end);
$function$;

CREATE OR REPLACE FUNCTION public.hide_candidates()
 RETURNS TABLE(id text, rule text, evidence text, url text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with f as (
    select distinct on (venue_id) venue_id, kind, detail, url from venue_site_flags
     where resolved_at is null
       and kind in ('closed', 'gambling_site', 'parked_domain', 'other_business', 'moved', 'closed_unclear', 'unreachable')
     order by venue_id,
       case kind when 'closed' then 1 when 'gambling_site' then 2 when 'parked_domain' then 3
                 when 'closed_unclear' then 4 when 'moved' then 5 when 'other_business' then 6 else 7 end,
       flagged_at desc
  ), bad as (   -- venues that can't be the one kept in a duplicate pair
    select distinct venue_id from venue_site_flags
     where resolved_at is null and kind in ('closed', 'gambling_site', 'parked_domain', 'closed_unclear', 'moved', 'other_business')
  ), elig as (
    select v.* from venues v
    where v.status = 'active' and v.id like 'ov-%' and v.test_owner is null and v.added_by is null
      and v.tier = 'listed' and not (coalesce(v.overrides, '{}'::jsonb) ? 'status') and v.reopened_at is null
      and v.admin_email_source is distinct from 'brewery'
      and v.hours_source is distinct from 'brewery' and v.hours_source is distinct from 'crackem'
      and not exists (select 1 from checkins x where x.venue_id = v.id)
      and not exists (select 1 from arrivals x where x.venue_id = v.id)
      and not exists (select 1 from events e where e.venue_id = v.id and e.gone_at is null
                        and (e.is_weekly or coalesce(e.event_date, e.starts_at::date) >= current_date))
  ), dup as (
    select v.id, k.name keeper, k.id keeper_id
      from elig v
      cross join lateral (
        select o.id, o.name from venues o
         where o.id <> v.id and o.status = 'active' and o.test_owner is null and o.location is not null
           and st_dwithin(o.location, v.location, 75)
           and venue_first_word(o.name) = venue_first_word(v.name) and venue_first_word(v.name) <> ''
           and o.id not in (select venue_id from bad)
           and (venue_info_score(o), v.id) > (venue_info_score(v), o.id)
         order by venue_info_score(o) desc, o.id limit 1) k
     where v.location is not null
  ), c as (
    select v.id,
      case when f.kind = 'closed' then 'site_says_closed'
           when f.kind in ('gambling_site', 'parked_domain', 'closed_unclear', 'moved', 'other_business') then f.kind
           when d.id is not null then 'duplicate'
           when f.kind = 'unreachable' and coalesce(v.instagram_handle, '') <> '' then 'site_unreachable'
           when coalesce(v.instagram_handle, '') = '' and coalesce(v.website, '') <> ''
                and coalesce((v.site_check->>'counted_fails')::int, 0) >= 2
                and (v.site_check->>'last_failed_at')::date - (v.site_check->>'first_failed_at')::date >= 7
             then 'site_unreachable'
           when coalesce(v.website, '') = '' and coalesce(v.instagram_handle, '') = '' then 'no_website_no_instagram'
      end rule,
      case when f.kind is not null and f.kind <> 'unreachable' then f.detail
           when d.id is not null then 'same spot as ' || d.keeper || ' (' || d.keeper_id || '), which has more information'
           when f.kind = 'unreachable' then f.detail
           when coalesce(v.website, '') = '' then 'no website and no Instagram on file'
           else coalesce(v.site_check->>'error', 'site failed') || ' (failed ' || coalesce(v.site_check->>'first_failed_at', '?')
                || ' and ' || coalesce(v.site_check->>'last_failed_at', '?') || ')' end evidence,
      coalesce(f.url, v.site_check->>'url', v.website) url
    from elig v left join f on f.venue_id = v.id left join dup d on d.id = v.id
  )
  select id, rule, left(evidence, 300), url from c where rule is not null order by id;
$function$;

CREATE OR REPLACE FUNCTION public.apply_hide_rules(p_dry_run boolean DEFAULT true, p_max integer DEFAULT 300)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  live boolean := not p_dry_run and coalesce((select enabled from flags where key = 'auto_hide_venues'), false);
  today text := to_char((now() at time zone 'America/New_York')::date, 'YYYY-MM-DD');
  hide jsonb := '[]'; back jsonb := '[]'; review jsonb; review_total int;
  over boolean := false;   -- Aubrey, Dec 27: no nightly cap (p_max kept for callers, ignored)
  v venues;
begin
  select coalesce(jsonb_agg(hide_rule_item(x, h.rule, h.evidence, h.url) order by x.id), '[]') into hide
    from hide_candidates() h join venues x on x.id = h.id;

  for v in select * from venues where status = 'auto_hidden'
             and overrides->>'hidden_rule' = 'no_website_no_instagram'
             and (coalesce(website, '') <> '' or coalesce(instagram_handle, '') <> '') order by id loop
    back := back || hide_rule_item(v, 'no_website_no_instagram',
      'now has ' || case when coalesce(v.website, '') <> '' then 'website ' || v.website
                         else 'Instagram @' || v.instagram_handle end, v.website);
  end loop;

  if live then
    update venues set overrides = coalesce(overrides, '{}'::jsonb) || jsonb_build_object(
             'status', 'auto_hidden', 'hidden_rule', h->>'rule', 'hidden_at', today), updated_at = now()
      from jsonb_array_elements(hide) h where venues.id = h->>'id';
    update venue_site_flags f set resolved_at = now(), resolution = 'auto_hidden'
      from jsonb_array_elements(hide) h
     where f.venue_id = h->>'id' and f.resolved_at is null and f.kind <> 'ig_guess';
    update venues set overrides = overrides - 'status' - 'hidden_rule' - 'hidden_at', status = 'active', updated_at = now()
      from jsonb_array_elements(back) b where venues.id = b->>'id';
  end if;

  -- Nothing is left for review now; kept so the email code still gets the fields it expects.
  with q as (
    select f.venue_id, f.kind, f.detail, f.url, f.flagged_at from venue_site_flags f join venues y on y.id = f.venue_id
     where f.resolved_at is null and y.status = 'active'
       and f.kind in ('other_business', 'moved', 'closed_unclear', 'unreachable')
       and not exists (select 1 from hide_candidates() h where h.id = f.venue_id))
  select count(*), coalesce(jsonb_agg(hide_rule_item(x, q.kind, q.detail, q.url) order by q.flagged_at desc)
                              filter (where q.flagged_at > now() - interval '26 hours'), '[]')
    into review_total, review from q join venues x on x.id = q.venue_id;

  return jsonb_build_object(
    'mode', case when live then 'live' else 'preview' end, 'over_limit', over, 'max', p_max,
    'hidden', case when live then hide else '[]'::jsonb end,
    'would_hide', case when live then '[]'::jsonb else hide end,
    'restored', case when live then back else '[]'::jsonb end,
    'would_restore', case when live then '[]'::jsonb else back end,
    'review', review, 'review_total', review_total,
    'unchecked', (select count(*) from venues where status = 'active' and market_id like 'us-%'
                    and coalesce(website, '') <> '' and site_checked_at is null));
end;
$function$;

update flags set enabled = true where key = 'auto_hide_venues';
