-- Liebation: break length between rounds chosen per night (Aubrey, Dec 22). The schedule form
-- asks for it (default = the dc_break_secs setting, 10 minutes), and staff can change it on a
-- night's control screen, even during a break. Null = use the setting as before.

alter table dc_nights add column if not exists break_secs int check (break_secs between 30 and 3600);

-- The night's own break wins over its settings snapshot and the shared setting.
create or replace function dc_set(p_night dc_nights, p_key text) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(case when p_key = 'dc_break_secs' then p_night.break_secs end,
                  (p_night.settings->>p_key)::numeric, dc_cfg(p_key, p_night.venue_id));
$$;

-- New optional last argument p_break_mins: drop the old signature so the app's call isn't ambiguous.
drop function if exists dc_schedule_night(text[], timestamp, text, text, boolean, boolean, bigint[]);
create or replace function dc_schedule_night(p_venues text[], p_local_start timestamp, p_mode text,
                                             p_promo text, p_no_charge boolean, p_rematch boolean default null,
                                             p_promo_ids bigint[] default null, p_break_mins numeric default null) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  vid text;
  v venues;
  st timestamptz;
  nid bigint;
  ids bigint[] := '{}';
begin
  if p_break_mins is not null and (p_break_mins < 0.5 or p_break_mins > 60) then
    raise exception 'Break must be between 0.5 and 60 minutes';
  end if;
  foreach vid in array p_venues loop
    if not dc_can_manage(vid) then raise exception 'not allowed'; end if;
    select * into v from venues where id = vid;
    if not found then raise exception 'unknown venue %', vid; end if;
    st := p_local_start at time zone venue_tz(vid);
    insert into dc_nights (venue_id, market_id, starts_at, local_date, mode, promo_text, room_code, no_charge,
                           status, phase, phase_ends_at, created_by, rematch_allowed, promo_ids, break_secs)
    values (vid, v.market_id, st, venue_local_date(vid, st), coalesce(p_mode, 'family'), nullif(trim(coalesce(p_promo, '')), ''),
            dc_new_room_code(), coalesce(p_no_charge, false), 'scheduled', 'lobby',
            st - ((dc_cfg('dc_lobby_open_mins', vid)) * interval '1 minute'), auth.uid(),
            coalesce(p_rematch, dc_cfg('dc_rematch_on', vid) = 1),
            case when p_promo_ids is not null then
              coalesce((select array_agg(x) from unnest(p_promo_ids) x where exists (select 1 from dc_promos p where p.id = x and p.venue_id = vid)), '{}') end,
            round(p_break_mins * 60)::int)
    returning id into nid;
    if v.test_owner is null then
      insert into events (id, venue_id, market_id, title, category, event_date, starts_at, ends_at, source)
      values ('dc-' || nid, vid, v.market_id, 'Liebation game night', 'games', venue_local_date(vid, st), st,
              st + interval '1 hour', 'crackem')
      on conflict (id) do nothing;
      update dc_nights set event_id = 'dc-' || nid where id = nid;
    end if;
    ids := ids || nid;
  end loop;
  return jsonb_build_object('ok', true, 'ids', to_jsonb(ids));
end $$;
grant execute on function dc_schedule_night(text[], timestamp, text, text, boolean, boolean, bigint[], numeric) to authenticated;

-- A rematch keeps its night's break length.
create or replace function dc_nights_inherit_break() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.break_secs is null and new.parent_night_id is not null then
    select break_secs into new.break_secs from dc_nights where id = new.parent_night_id;
  end if;
  return new;
end $$;
drop trigger if exists dc_nights_inherit_break on dc_nights;
create trigger dc_nights_inherit_break before insert on dc_nights for each row execute function dc_nights_inherit_break();

-- Staff change a night's break (minutes; null = back to the setting). During a break the clock
-- moves by the difference, but never to less than 5 seconds from now.
create or replace function dc_set_break(p_night bigint, p_mins numeric) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  n dc_nights;
  old_s numeric;
  new_s numeric;
begin
  select * into n from dc_nights where id = p_night for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if not dc_can_manage(n.venue_id) then return jsonb_build_object('ok', false, 'reason', 'not_allowed'); end if;
  if n.status in ('finished', 'cancelled') then return jsonb_build_object('ok', false, 'reason', n.status); end if;
  if p_mins is not null and (p_mins < 0.5 or p_mins > 60) then
    return jsonb_build_object('ok', false, 'reason', 'range');
  end if;
  old_s := dc_set(n, 'dc_break_secs');
  update dc_nights set break_secs = round(p_mins * 60)::int where id = p_night returning * into n;
  new_s := dc_set(n, 'dc_break_secs');
  if n.phase = 'break' and n.status = 'live' and n.phase_ends_at is not null then
    update dc_nights set phase_ends_at = greatest(dc_now() + interval '5 seconds', phase_ends_at + (new_s - old_s) * interval '1 second')
     where id = p_night;
  elsif n.phase = 'break' and n.status = 'paused' and n.paused_remaining_ms is not null then
    update dc_nights set paused_remaining_ms = greatest(5000, paused_remaining_ms + ((new_s - old_s) * 1000)::int)
     where id = p_night;
  end if;
  return jsonb_build_object('ok', true, 'break_secs', new_s);
end $$;
revoke execute on function dc_set_break(bigint, numeric) from public, anon;
grant execute on function dc_set_break(bigint, numeric) to authenticated;
