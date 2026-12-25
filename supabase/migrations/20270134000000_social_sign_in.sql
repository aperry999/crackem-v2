-- Apple and Google sign-in beside the emailed code (Aubrey, Dec 25 2026).
--
-- 1. Switches: the app only shows each button when its flag is on. Both start off and are turned
--    on once the provider is set up in Supabase (Authentication > Sign In / Providers).
-- 2. Hide My Email: Apple can give the account a private relay address, which matches nothing
--    from the old app or Stripe. link_email_start/finish email a 6-digit code to the address the
--    person used before; once it's entered, the account's email becomes that address. Supabase
--    never overwrites a user's email from Apple on later sign-ins (identity data only), so it sticks.
-- 3. Apple token revoke (App Store 5.1.1(v)): the apple-token Edge Function keeps each Apple
--    user's refresh token in apple_tokens. Deleting the account cascades to that row; a trigger
--    moves the token to apple_revoke_queue and calls the apple-token Edge Function again (no sign-in: it only revokes queued tokens), which revokes
--    it with Apple. An hourly job retries, and emails Aubrey if a token still isn't revoked a day on.

insert into flags (key, enabled, note) values
  ('sign_in_apple', false, 'Show Sign in with Apple (iPhone builds from Dec 25 2026 on). Turn on after the Apple provider and apple-token secrets are set.'),
  ('sign_in_google', false, 'Show Continue with Google. Turn on after the Google provider and redirect URLs are set.')
on conflict (key) do nothing;

-- 2. Link an old email ---------------------------------------------------------------------------

create table if not exists email_link_codes (
  user_id      uuid primary key references auth.users (id) on delete cascade,
  email        text not null,
  code_hash    text not null,
  attempts     int not null default 0,
  sent_count   int not null default 1,
  window_start timestamptz not null default now(),
  expires_at   timestamptz not null
);
alter table email_link_codes enable row level security;  -- no policies: only the functions below

create or replace function email_link_hash(p_user uuid, p_code text) returns text
language sql immutable set search_path = public as $$
  select encode(sha256(convert_to(p_user::text || ':' || p_code, 'UTF8')), 'hex');
$$;
revoke execute on function email_link_hash(uuid, text) from public, anon, authenticated;

create or replace function link_email_start(p_email text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  em text := lower(trim(coalesce(p_email, '')));
  cur text;
  r email_link_codes;
  code text;
  k text;
begin
  if uid is null then raise exception 'not signed in'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or em like '%@privaterelay.appleid.com' then
    return jsonb_build_object('ok', false, 'reason', 'bad_email');
  end if;
  select lower(email) into cur from auth.users where id = uid;
  if cur = em then return jsonb_build_object('ok', false, 'reason', 'same'); end if;
  if exists (select 1 from auth.users where lower(email) = em and id <> uid) then
    return jsonb_build_object('ok', false, 'reason', 'in_use');
  end if;
  select decrypted_secret into k from vault.decrypted_secrets where name = 'sendgrid_api_key';
  if k is null then return jsonb_build_object('ok', false, 'reason', 'not_set_up'); end if;

  select * into r from email_link_codes where user_id = uid for update;
  if found and r.window_start > now() - interval '1 hour' and r.sent_count >= 5 then
    return jsonb_build_object('ok', false, 'reason', 'too_many');
  end if;
  -- gen_random_uuid() is the strong random source available here (pgcrypto sits in `extensions`).
  code := lpad(((('x' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 8))::bit(32)::bigint) % 1000000)::text, 6, '0');
  insert into email_link_codes (user_id, email, code_hash, attempts, sent_count, window_start, expires_at)
  values (uid, em, email_link_hash(uid, code), 0, 1, now(), now() + interval '15 minutes')
  on conflict (user_id) do update set
    email = excluded.email, code_hash = excluded.code_hash, attempts = 0, expires_at = excluded.expires_at,
    sent_count = case when email_link_codes.window_start > now() - interval '1 hour' then email_link_codes.sent_count + 1 else 1 end,
    window_start = case when email_link_codes.window_start > now() - interval '1 hour' then email_link_codes.window_start else now() end;

  perform net.http_post(
    url := 'https://api.sendgrid.com/v3/mail/send',
    headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Content-Type', 'application/json'),
    body := jsonb_build_object(
      'personalizations', jsonb_build_array(jsonb_build_object('to', jsonb_build_array(jsonb_build_object('email', em)))),
      'from', jsonb_build_object('email', 'alerts@whatscrackin.us', 'name', 'Crackem'),
      'reply_to', jsonb_build_object('email', 'aperry@crackem.beer', 'name', 'Aubrey'),
      'subject', 'Your Crackem code: ' || code,
      'content', jsonb_build_array(jsonb_build_object('type', 'text/plain', 'value',
        'Enter this code in the Crackem app to link this email to your account:' || E'\n\n' || code || E'\n\n'
        || 'It expires in 15 minutes. If you didn''t ask for this, you can ignore this email.' || E'\n\n' || 'Crackem'))));
  return jsonb_build_object('ok', true);
end;
$$;
revoke execute on function link_email_start(text) from public, anon;
grant execute on function link_email_start(text) to authenticated;

create or replace function link_email_finish(p_code text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  r email_link_codes;
begin
  if uid is null then raise exception 'not signed in'; end if;
  select * into r from email_link_codes where user_id = uid for update;
  if not found or r.expires_at < now() then return jsonb_build_object('ok', false, 'reason', 'expired'); end if;
  if r.attempts >= 5 then return jsonb_build_object('ok', false, 'reason', 'too_many'); end if;
  if r.code_hash <> email_link_hash(uid, trim(coalesce(p_code, ''))) then
    update email_link_codes set attempts = attempts + 1 where user_id = uid;
    return jsonb_build_object('ok', false, 'reason', 'wrong');
  end if;
  if exists (select 1 from auth.users where lower(email) = r.email and id <> uid) then
    delete from email_link_codes where user_id = uid;
    return jsonb_build_object('ok', false, 'reason', 'in_use');
  end if;
  update auth.users
     set email = r.email, email_confirmed_at = coalesce(email_confirmed_at, now()), updated_at = now()
   where id = uid;
  delete from email_link_codes where user_id = uid;
  -- Plus is matched in Stripe by email: look again with the linked address.
  begin
    perform plus_refresh();
  exception when others then null;
  end;
  return jsonb_build_object('ok', true);
end;
$$;
revoke execute on function link_email_finish(text) from public, anon;
grant execute on function link_email_finish(text) to authenticated;

-- 3. Apple token revoke --------------------------------------------------------------------------

create table if not exists apple_tokens (
  user_id       uuid primary key references auth.users (id) on delete cascade,
  client_id     text not null,
  refresh_token text not null,
  updated_at    timestamptz not null default now()
);
alter table apple_tokens enable row level security;  -- service role only (apple-token function)

create table if not exists apple_revoke_queue (
  id            bigserial primary key,
  client_id     text not null,
  refresh_token text not null,
  queued_at     timestamptz not null default now(),
  tries         int not null default 0,
  last_error    text,
  alerted_at    timestamptz
);
alter table apple_revoke_queue enable row level security;  -- service role only (apple-token function)

create or replace function apple_revoke_kick() returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  if exists (select 1 from apple_revoke_queue where tries < 30) then
    perform net.http_post(url := 'https://dxdeqsoixtrbxyyhefdg.supabase.co/functions/v1/apple-token',
                          body := '{}'::jsonb, headers := jsonb_build_object('Content-Type', 'application/json'));
  end if;
  -- One email per token that still isn't revoked a day after the account was deleted.
  if exists (select 1 from apple_revoke_queue where queued_at < now() - interval '1 day' and alerted_at is null) then
    perform email_aubrey('Crackem: Apple sign-in token not revoked',
      'A member who used Sign in with Apple deleted their account, but revoking their Apple token keeps failing. '
      || 'Last error: ' || coalesce((select last_error from apple_revoke_queue where alerted_at is null order by queued_at limit 1), 'none') || E'\n\n'
      || 'Check the apple-token function logs in Supabase and the APPLE_SIWA_KEY / APPLE_SIWA_KEY_ID secrets.');
    update apple_revoke_queue set alerted_at = now() where queued_at < now() - interval '1 day' and alerted_at is null;
  end if;
end;
$$;
revoke execute on function apple_revoke_kick() from public, anon, authenticated;

create or replace function apple_tokens_queue_revoke() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into apple_revoke_queue (client_id, refresh_token) values (old.client_id, old.refresh_token);
  begin
    perform net.http_post(url := 'https://dxdeqsoixtrbxyyhefdg.supabase.co/functions/v1/apple-token',
                          body := '{}'::jsonb, headers := jsonb_build_object('Content-Type', 'application/json'));
  exception when others then null;  -- the hourly job retries; never block deleting an account
  end;
  return old;
end;
$$;
create or replace trigger apple_tokens_revoke_on_delete
  before delete on apple_tokens for each row execute function apple_tokens_queue_revoke();

select cron.schedule('apple-revoke-retry', '41 * * * *', 'select public.apple_revoke_kick()');
