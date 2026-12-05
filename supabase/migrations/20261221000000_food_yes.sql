-- Food "Yes" (Aubrey, Dec 5: at Rockpit you can order BBQ from the restaurant next door; it isn't
-- their own kitchen). Edit listing's Kitchen item gets "Yes", stored as kitchen {"value": "yes",
-- "types": ["food_yes"]}: counts as food on site everywhere kitchen = yes does, and the app
-- labels it "Food available" instead of "Kitchen". Same shape as food_hall.

create or replace function admin_update_venue(p_venue text, p_edit jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  ov jsonb := '{}'::jsonb;
  k text;
  val text;
  cf jsonb;
  gone text[] := '{}';
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if not exists (select 1 from venues where id = p_venue) then raise exception 'unknown venue'; end if;

  foreach k in array array['name', 'address', 'town', 'website', 'instagram_handle', 'status', 'lat', 'lon'] loop
    if p_edit ? k then ov := ov || jsonb_build_object(k, p_edit->k); end if;
  end loop;
  if ov ? 'status' and ov->>'status' not in ('active', 'closed') then raise exception 'bad status'; end if;
  if ov ? 'name' and length(trim(ov->>'name')) < 2 then raise exception 'name too short'; end if;
  if ov <> '{}'::jsonb then
    update venues set overrides = overrides || ov, updated_at = now() where id = p_venue;
  end if;

  if p_edit ? 'hours' then
    if jsonb_typeof(p_edit->'hours') = 'object' then
      update venues set hours = p_edit->'hours', hours_source = 'crackem',
                        hours_confirmed_at = now(), hours_disputed_at = null, updated_at = now()
       where id = p_venue;
    else  -- cleared: the nightly website/Instagram read takes over again
      update venues set hours = null, hours_source = null, updated_at = now() where id = p_venue;
    end if;
  end if;

  if p_edit ? 'fit' then
    select community_fit into cf from venues where id = p_venue;
    for k, val in select key, value #>> '{}' from jsonb_each(p_edit->'fit') loop
      if k not in ('kids', 'dogs', 'kitchen', 'food_trucks', 'cocktails', 'wine', 'cider', 'seltzer',
                   'na_beer', 'mocktails', 'low_abv', 'outdoor_seating', 'covered_outdoor', 'indoor_ac') then
        raise exception 'unknown item %', k;
      end if;
      if val = 'unknown' or val is null then
        cf := cf - k;
        gone := gone || k;
      else
        cf := cf || jsonb_build_object(k,
          case when k = 'kids' and val like 'until %'
                 then jsonb_build_object('value', 'welcome', 'until', substr(val, 7))
               when k = 'kitchen' and val in ('food_hall', 'food_yes')
                 then jsonb_build_object('value', 'yes', 'types', jsonb_build_array(val))
               else jsonb_build_object('value', val) end
          || jsonb_build_object('source', 'crackem', 'confidence', 'high', 'confirmed_at', now()));
      end if;
    end loop;
    -- One update, so the merge trigger sees the new community_fit; answers removed here also
    -- leave group_fit (the Instagram extraction's own answer returns with the nightly load).
    update venues set community_fit = cf, group_fit = group_fit - gone, updated_at = now() where id = p_venue;
  end if;

  -- Open suggestions about this venue count as handled.
  update venue_reports set digested_at = now() where venue_id = p_venue and digested_at is null;
  return (select to_jsonb(v) - 'location' from venues v where id = p_venue);
end;
$$;
grant execute on function admin_update_venue(text, jsonb) to authenticated;
