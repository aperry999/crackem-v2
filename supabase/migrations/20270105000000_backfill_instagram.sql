-- Backfill reads the brewery's Instagram handle too (Aubrey, Dec 12). It's the profile the
-- brewery's own site links to, kept only when the venue has no handle yet (staff edits still win
-- through overrides). Venues checked before this get their home page re-read once for it
-- (backfill_ig_batch / backfill_ig_save, no Claude); site_check.instagram marks them done.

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
      instagram_handle = coalesce(nullif(v.instagram_handle, ''), nullif(lower(r->>'instagram'), '')),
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

create or replace function backfill_ig_batch(p_limit int)
returns table (id text, url text)
language sql stable security definer set search_path = public as $$
  select v.id, coalesce(v.site_check->>'final', v.website)
    from venues v
   where v.status = 'active' and v.market_id like 'us-%'
     and v.site_checked_at is not null and coalesce(v.instagram_handle, '') = ''
     and not (v.site_check ? 'instagram') and v.site_check ? 'final'
   order by v.site_checked_at
   limit p_limit;
$$;
revoke execute on function backfill_ig_batch(int) from public, anon, authenticated;

-- p_rows: [{id, instagram}] (instagram null when the home page has no profile link)
create or replace function backfill_ig_save(p_rows jsonb)
returns int
language sql security definer set search_path = public as $$
  with u as (
    update venues v set
      instagram_handle = coalesce(nullif(v.instagram_handle, ''), nullif(lower(r->>'instagram'), '')),
      site_check = coalesce(v.site_check, '{}'::jsonb) || jsonb_build_object('instagram', coalesce(lower(r->>'instagram'), ''))
    from jsonb_array_elements(p_rows) r
    where v.id = r->>'id'
    returning 1)
  select count(*)::int from u;
$$;
revoke execute on function backfill_ig_save(jsonb) from public, anon, authenticated;
