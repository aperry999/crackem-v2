-- Crackem Plus (Aubrey, Dec 2): redeeming a brewery incentive needs an active Plus membership,
-- $5.99/month through Stripe (same as the current app, ~20 members today).
--
-- How membership is known, with no webhook or server to run:
--   * The database asks Stripe directly (pg_net, key in Vault): "which subscriptions does the
--     customer with this email have?" Members are matched by the email they sign in with, so
--     today's subscribers carry over with nothing to do.
--   * The app asks for a refresh after Checkout, on the Plus screen, and before redeeming when
--     the last check is over a day old or past the paid-through date. Between checks the
--     database trusts the saved paid-through date (valid_until).
--   * Joining: Stripe Payment Link (app_config plus_payment_link); managing/cancelling: Stripe's
--     customer portal login link (app_config plus_portal_link). Both are set by Aubrey in SQL.
--   * Deleting an account cancels the subscription (Stripe keeps its own payment records).
--
-- States: incentives only show where the attorney has approved redeeming them
-- (incentive_states; Florida approved). A brewery's state comes from venues.state, else its
-- city's (markets.state).

create extension if not exists pg_net;

-- Settings the app reads (links, price label). Public read, set in SQL by Aubrey.
create table if not exists app_config (
  key   text primary key,
  value text not null
);
alter table app_config enable row level security;
drop policy if exists "public read" on app_config;
create policy "public read" on app_config for select using (true);
insert into app_config (key, value) values ('plus_price_label', '$5.99 a month') on conflict do nothing;

-- States --------------------------------------------------------------------------------------
alter table markets add column if not exists state text;
update markets set state = 'FL' where id = 'orlando' and state is null;
update markets set state = 'NC' where id = 'charlotte' and state is null;
alter table venues add column if not exists state text;   -- two letters; Overture loader fills it

create table if not exists incentive_states (
  state       text primary key check (state ~ '^[A-Z]{2}$'),
  approved    boolean not null default true,
  note        text,
  updated_at  timestamptz not null default now()
);
alter table incentive_states enable row level security;   -- read through the functions below
insert into incentive_states (state, approved, note) values ('FL', true, 'Attorney vetted redemption (Aubrey, Dec 2026)')
on conflict (state) do nothing;

create or replace function venue_state(p_venue text) returns text
language sql stable security definer set search_path = public as $$
  select coalesce(v.state, m.state) from venues v left join markets m on m.id = v.market_id where v.id = p_venue;
$$;

create or replace function incentive_state_ok(p_venue text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select approved from incentive_states where state = venue_state(p_venue)), false);
$$;

-- Memberships ---------------------------------------------------------------------------------
create table if not exists plus_members (
  user_id         uuid primary key references auth.users(id) on delete cascade,
  status          text not null default 'none',   -- Stripe subscription status, or 'none'
  valid_until     timestamptz,                    -- paid through (current period end)
  stripe_customer text,
  stripe_subscription text,
  checked_at      timestamptz,
  pending_request bigint                          -- pg_net request id while a check is in flight
);
alter table plus_members enable row level security;
drop policy if exists "own membership" on plus_members;
create policy "own membership" on plus_members for select using (user_id = auth.uid());

-- Aubrey runs once in the SQL editor: select set_stripe_key('rk_live_...');
-- A restricted key with Customers: Read and Subscriptions: Write is enough.
create or replace function set_stripe_key(p_key text) returns void
language plpgsql security definer set search_path = public, vault as $$
begin
  if exists (select 1 from vault.secrets where name = 'stripe_api_key') then
    perform vault.update_secret((select id from vault.secrets where name = 'stripe_api_key'), p_key);
  else
    perform vault.create_secret(p_key, 'stripe_api_key');
  end if;
end;
$$;
revoke execute on function set_stripe_key(text) from public, anon, authenticated;

create or replace function stripe_key() returns text
language sql stable security definer set search_path = public, vault as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'stripe_api_key';
$$;
revoke execute on function stripe_key() from public, anon, authenticated;

create or replace function is_plus(p_user uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from plus_members where user_id = p_user
                  and status in ('active', 'trialing', 'past_due') and valid_until > now());
$$;
revoke execute on function is_plus(uuid) from public, anon, authenticated;

-- Ask Stripe about the signed-in member (by email). Returns at once; plus_status() picks up
-- the answer a second or two later.
create or replace function plus_refresh() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  em text;
  k text := stripe_key();
  rid bigint;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if k is null then return jsonb_build_object('ok', false, 'reason', 'not_set_up'); end if;
  select lower(email) into em from auth.users where id = uid;
  if em is null then return jsonb_build_object('ok', false, 'reason', 'no_email'); end if;
  insert into plus_members (user_id) values (uid) on conflict do nothing;
  -- At most one check every 5 seconds per member.
  if exists (select 1 from plus_members where user_id = uid and pending_request is not null
              and checked_at > now() - interval '5 seconds') then
    return jsonb_build_object('ok', true, 'pending', true);
  end if;
  rid := net.http_get(
    url := 'https://api.stripe.com/v1/customers',
    params := jsonb_build_object('email', em, 'limit', '10', 'expand[]', 'data.subscriptions'),
    headers := jsonb_build_object('Authorization', 'Bearer ' || k));
  update plus_members set pending_request = rid, checked_at = now() where user_id = uid;
  return jsonb_build_object('ok', true, 'pending', true);
end;
$$;
grant execute on function plus_refresh() to authenticated;

-- Fold a Stripe answer (customers with subscriptions) into plus_members. The best live
-- subscription wins; Plus price ids can be limited with app_config plus_price_ids (comma list).
create or replace function apply_stripe_customers(p_user uuid, p_body jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  prices text[] := (select string_to_array(value, ',') from app_config where key = 'plus_price_ids');
  best record;
begin
  select c->>'id' as customer, s->>'id' as subscription, s->>'status' as status,
         to_timestamp(coalesce((s->>'current_period_end')::bigint,
                               (s#>>'{items,data,0,current_period_end}')::bigint)) as period_end
    into best
    from jsonb_array_elements(coalesce(p_body->'data', '[]')) c
    cross join lateral jsonb_array_elements(coalesce(c#>'{subscriptions,data}', '[]')) s
   where s->>'status' in ('active', 'trialing', 'past_due')
     and (prices is null or s#>>'{items,data,0,price,id}' = any(prices))
   order by period_end desc nulls last
   limit 1;
  if best.subscription is null then
    update plus_members set status = 'none', valid_until = null, stripe_subscription = null,
           stripe_customer = coalesce((p_body#>>'{data,0,id}'), stripe_customer), pending_request = null,
           checked_at = now()
     where user_id = p_user;
  else
    update plus_members set status = best.status, valid_until = best.period_end, stripe_customer = best.customer,
           stripe_subscription = best.subscription, pending_request = null, checked_at = now()
     where user_id = p_user;
  end if;
end;
$$;
revoke execute on function apply_stripe_customers(uuid, jsonb) from public, anon, authenticated;

-- Your membership. pending = a check with Stripe is still on its way (ask again in a second).
create or replace function plus_status() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  m plus_members;
  resp record;
begin
  if uid is null then return jsonb_build_object('plus', false, 'status', 'signed_out'); end if;
  select * into m from plus_members where user_id = uid;
  if found and m.pending_request is not null then
    select status_code, content into resp from net._http_response where id = m.pending_request;
    if found then
      if resp.status_code = 200 then
        perform apply_stripe_customers(uid, resp.content::jsonb);
      else
        update plus_members set pending_request = null where user_id = uid;   -- keep the last answer
        raise warning 'stripe check failed: % %', resp.status_code, left(resp.content, 200);
      end if;
      select * into m from plus_members where user_id = uid;
    elsif m.checked_at < now() - interval '1 minute' then
      update plus_members set pending_request = null where user_id = uid;    -- lost; allow a new check
      m.pending_request := null;
    end if;
  end if;
  return jsonb_build_object(
    'plus', coalesce(m.status in ('active', 'trialing', 'past_due') and m.valid_until > now(), false),
    'status', coalesce(m.status, 'none'),
    'valid_until', m.valid_until,
    'checked_at', m.checked_at,
    'pending', m.pending_request is not null);
end;
$$;
grant execute on function plus_status() to authenticated;

-- Delete my account: cancels Plus at Stripe (their payment records stay with Stripe), then
-- removes the account and everything tied to it.
drop function if exists delete_my_account();
create or replace function delete_my_account() returns jsonb
language plpgsql security definer set search_path = public, auth as $$
declare
  uid uuid := auth.uid();
  sub text;
  k text := stripe_key();
begin
  if uid is null then raise exception 'not signed in'; end if;
  select stripe_subscription into sub from plus_members where user_id = uid and status in ('active', 'trialing', 'past_due');
  if sub is not null and k is not null then
    begin
      perform net.http_delete(url := 'https://api.stripe.com/v1/subscriptions/' || sub,
                              headers := jsonb_build_object('Authorization', 'Bearer ' || k));
    exception when others then
      -- Never block deleting the account; tell Aubrey to cancel it by hand.
      perform email_aubrey('Crackem Plus: cancel ' || sub || ' in Stripe',
        'A member deleted their account but the automatic cancel failed (' || sqlerrm || '). Cancel subscription ' || sub || ' in the Stripe dashboard.');
    end;
  end if;
  delete from auth.users where id = uid;
  return jsonb_build_object('ok', true, 'cancelled_plus', sub is not null);
end;
$$;
grant execute on function delete_my_account() to authenticated;

-- Incentives: only in approved states; redeeming needs Plus --------------------------------------

create or replace function incentive_status(p_venues text[])
returns table (venue_id text, incentive_id bigint, title text, details text, redeem_days int, available_at timestamptz)
language sql stable security definer set search_path = public as $$
  select i.venue_id, i.id, i.title, i.details, i.redeem_days,
         case when auth.uid() is null then null else incentive_available_at(i.id, auth.uid()) end
    from venue_incentives i join venues v on v.id = i.venue_id
   where i.active and v.status = 'active' and i.venue_id = any(p_venues)
     and flag_on('brewery_incentives') and incentive_state_ok(i.venue_id);
$$;

-- Arrival notification only for members (a nudge to people who can use it).
create or replace function arrival_incentive(p_venue text)
returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('incentive_id', s.incentive_id, 'title', s.title, 'venue_name', v.name)
    from incentive_status(array[p_venue]) s join venues v on v.id = s.venue_id
   where s.available_at is null and auth.uid() is not null and is_plus(auth.uid());
$$;

create or replace function redeem_incentive(p_incentive bigint, p_lat float8, p_lon float8,
                                            p_mocked boolean default false, p_commit boolean default false)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  i venue_incentives;
  v venues;
  avail timestamptz;
  rid bigint;
  here geography := st_setsrid(st_makepoint(p_lon, p_lat), 4326)::geography;
  pend checkins;
  cid bigint;
  checkin jsonb;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if not flag_on('brewery_incentives') then return jsonb_build_object('ok', false, 'reason', 'off'); end if;
  select * into i from venue_incentives where id = p_incentive and active;
  if not found or not incentive_state_ok(i.venue_id) then return jsonb_build_object('ok', false, 'reason', 'gone'); end if;
  if not is_plus(uid) then return jsonb_build_object('ok', false, 'reason', 'not_plus'); end if;
  select * into v from venues where id = i.venue_id;
  if p_mocked then return jsonb_build_object('ok', false, 'reason', 'mock_location'); end if;
  if v.location is null or p_lat is null or st_distance(v.location, here) > 150 then
    return jsonb_build_object('ok', false, 'reason', 'too_far');
  end if;
  -- One at a time per person and incentive, so a double tap can't redeem twice.
  perform pg_advisory_xact_lock(hashtextextended(uid::text || ':' || p_incentive, 0));
  avail := incentive_available_at(p_incentive, uid);
  if avail is not null then
    return jsonb_build_object('ok', false, 'reason', 'not_yet', 'available_at', avail);
  end if;
  if not p_commit then return jsonb_build_object('ok', true, 'committed', false); end if;
  insert into incentive_redemptions (incentive_id, user_id, redeem_days) values (p_incentive, uid, i.redeem_days)
  returning id into rid;

  -- Redeeming checks you in on the spot (no 15-minute wait), unless you already are.
  if not exists (select 1 from checkins where user_id = uid and venue_id = i.venue_id and status = 'confirmed'
                 and confirmed_at > now() - interval '4 hours') then
    select * into pend from checkins where user_id = uid and venue_id = i.venue_id and status = 'pending'
       and created_at > now() - interval '3 hours' order by created_at desc limit 1;
    if found then
      cid := pend.id;
      update checkins set status = 'confirmed', confirmed_at = now(), method = 'incentive', location = here where id = cid;
    else
      insert into checkins (user_id, venue_id, location, status, dwell_from, confirmed_at, method)
      values (uid, i.venue_id, here, 'confirmed', now(), now(), 'incentive')
      returning id into cid;
    end if;
    checkin := finish_check_in(cid) || jsonb_build_object('pending_checkin', pend.id);
  end if;

  return jsonb_build_object('ok', true, 'committed', true, 'redemption_id', rid, 'redeemed_at', now(),
                            'available_at', now() + make_interval(days => i.redeem_days), 'checkin', checkin);
end;
$$;

-- Edit listing shows whether the brewery's state allows incentives.
drop function if exists admin_get_incentive(text);
create or replace function admin_get_incentive(p_venue text)
returns table (title text, details text, redeem_days int, active boolean, state text, state_ok boolean)
language sql stable security definer set search_path = public as $$
  select i.title, i.details, i.redeem_days, i.active, venue_state(p_venue), incentive_state_ok(p_venue)
    from (select 1) one
    left join venue_incentives i on i.venue_id = p_venue
   where is_admin();
$$;
grant execute on function admin_get_incentive(text) to authenticated;

-- Overture load now carries the state ------------------------------------------------------
create or replace function upsert_overture_venues(p_rows jsonb)
returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  with r as (
    select x.*, st_setsrid(st_makepoint(x.lon, x.lat), 4326)::geography as g
    from jsonb_to_recordset(p_rows) as x(id text, overture_id text, name text, address text, town text,
                                         website text, instagram text, lat double precision,
                                         lon double precision, market_id text, closed boolean, state text)
  ), fresh as (
    select r.* from r
    where not exists (                       -- already a registry venue (nightly cities)
      select 1 from venues v
       where v.id not like 'ov-%' and v.status = 'active'
         and (v.overture_id = r.overture_id or st_dwithin(v.location, r.g, 150)))
  ), up as (
    insert into venues (id, market_id, name, status, tier, website, instagram_handle, address, town,
                        location, overture_id, state)
    select id, market_id, name, case when closed then 'closed' else 'active' end, 'listed',
           nullif(website, ''), nullif(instagram, ''), nullif(address, ''), nullif(town, ''), g, overture_id,
           nullif(state, '')
    from fresh
    on conflict (id) do update set
      market_id = excluded.market_id, name = excluded.name,
      status = case when excluded.status = 'closed' then 'closed'
                    when venues.status = 'closed' then 'active' else venues.status end,
      website = coalesce(venues.website, excluded.website),
      instagram_handle = coalesce(venues.instagram_handle, excluded.instagram_handle),
      address = excluded.address, town = excluded.town, location = excluded.location,
      overture_id = excluded.overture_id, state = coalesce(excluded.state, venues.state), updated_at = now()
    returning 1
  )
  select count(*) into n from up;

  -- A registry venue added later next to an Overture one: hide the Overture copy.
  update venues o set status = 'duplicate', updated_at = now()
   where o.id like 'ov-%' and o.status = 'active'
     and exists (select 1 from venues v where v.id not like 'ov-%' and v.status = 'active'
                   and st_dwithin(v.location, o.location, 150));
  return n;
end;
$$;
revoke execute on function upsert_overture_venues(jsonb) from public, anon, authenticated;
