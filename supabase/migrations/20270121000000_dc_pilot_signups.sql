-- Liebation pilot signups (Aubrey, Dec 16). Toll Road regulars scan a QR code at the bar and land
-- on crackem.us/liebation/pilot?src=tollroad, which calls dc_pilot_signup with the publishable key.
-- Nobody can read or write the table directly; the page only ever gets back {ok: true}.
-- A new signup gets a confirmation email through SendGrid (same key and sender as email_aubrey).
-- Admin list: dc_pilot_admin(), shown at crackem.us/liebation/admin after signing in as an admin.

create table if not exists dc_pilot_signups (
  id               uuid primary key default gen_random_uuid(),
  first_name       text not null,
  last_name        text not null,
  email            text not null unique,                   -- lowercased and trimmed
  phone_type       text not null check (phone_type in ('ios', 'android')),
  is_21            boolean not null check (is_21 = true),
  email_consent    boolean not null check (email_consent = true),
  source           text not null default 'direct',         -- from ?src=
  venue_id         text references venues(id),             -- venues use text ids ('toll-road')
  status           text not null default 'new'
                   check (status in ('new', 'invited', 'installed', 'declined', 'played')),
  invited_night_id bigint references dc_nights(id),         -- dc_nights ids are bigint
  unsubscribe_token uuid not null default gen_random_uuid() unique,
  unsubscribed_at  timestamptz,
  created_at       timestamptz not null default now()
);
create index if not exists dc_pilot_signups_created on dc_pilot_signups (created_at desc);

alter table dc_pilot_signups enable row level security;
revoke all on dc_pilot_signups from anon, authenticated;

-- Submit attempts per IP (hashed), for the rate limit. Rows older than a day are cleared as we go.
create table if not exists dc_pilot_attempts (
  ip_hash text not null,
  at      timestamptz not null default now()
);
create index if not exists dc_pilot_attempts_ip on dc_pilot_attempts (ip_hash, at);
alter table dc_pilot_attempts enable row level security;
revoke all on dc_pilot_attempts from anon, authenticated;

-- Small text settings for the pilot. testflight_url: the public TestFlight link added to the iPhone
-- version of the confirmation email; empty means leave it out.
create table if not exists dc_pilot_settings (
  key   text primary key,
  value text
);
alter table dc_pilot_settings enable row level security;
revoke all on dc_pilot_settings from anon, authenticated;
insert into dc_pilot_settings (key, value) values ('testflight_url', null) on conflict (key) do nothing;

-- The caller's IP as PostgREST passes it on (first x-forwarded-for hop, else cf-connecting-ip).
create or replace function dc_request_ip() returns text
language sql stable set search_path = public as $$
  select coalesce(
    nullif(trim(split_part(current_setting('request.headers', true)::json ->> 'x-forwarded-for', ',', 1)), ''),
    nullif(trim(current_setting('request.headers', true)::json ->> 'cf-connecting-ip'), ''),
    'unknown');
$$;
revoke execute on function dc_request_ip() from public, anon, authenticated;

create or replace function dc_pilot_send_confirmation(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare
  k text;
  s dc_pilot_signups;
  phone text;
  tf text;
  unsub text;
  body text;
  html text;
begin
  select * into s from dc_pilot_signups where id = p_id;
  if not found then return; end if;
  select decrypted_secret into k from vault.decrypted_secrets where name = 'sendgrid_api_key';
  if k is null then return; end if;                      -- no key yet: nothing sent, nothing fails
  phone := case s.phone_type when 'ios' then 'iPhone' else 'Android' end;
  select nullif(trim(value), '') into tf from dc_pilot_settings where key = 'testflight_url';
  unsub := 'https://crackem.us/liebation/unsubscribe?t=' || s.unsubscribe_token;

  body := 'Hey ' || s.first_name || E',\n\n'
       || E'You''re on the list for Liebation at Toll Road Brewing.\n\n'
       || 'We''re starting with a few small test nights, so spots are limited. When we have one '
       || 'for you, we''ll email the date and how to get the app on your ' || phone || E'.\n\n'
       || case when s.phone_type = 'ios' and tf is not null
               then E'Want a head start? Open this link on your iPhone to get the test version of the app through TestFlight:\n'
                    || tf || E'\n\n'
               else '' end
       || E'See you at the bar.\nAubrey, Crackem\n\n'
       || E'Don''t want these emails? Unsubscribe: ' || unsub || E'\n';

  html := '<div style="font-family:Arial,Helvetica,sans-serif;font-size:16px;line-height:1.5;color:#1B1B1F;max-width:520px">'
       || '<p>Hey ' || replace(replace(replace(s.first_name, '&', '&amp;'), '<', '&lt;'), '>', '&gt;') || ',</p>'
       || '<p>You''re on the list for Liebation at Toll Road Brewing.</p>'
       || '<p>We''re starting with a few small test nights, so spots are limited. When we have one for you, '
       || 'we''ll email the date and how to get the app on your ' || phone || '.</p>'
       || case when s.phone_type = 'ios' and tf is not null
               then '<p>Want a head start? <a href="' || tf || '" style="color:#B8741A">Open this link on your iPhone</a> '
                    || 'to get the test version of the app through TestFlight.</p>'
               else '' end
       || '<p>See you at the bar.<br>Aubrey, Crackem</p>'
       || '<p style="font-size:12px;color:#777;margin-top:32px"><a href="' || unsub
       || '" style="color:#777">Unsubscribe</a></p></div>';

  perform net.http_post(
    url := 'https://api.sendgrid.com/v3/mail/send',
    headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Content-Type', 'application/json'),
    body := jsonb_build_object(
      'personalizations', jsonb_build_array(jsonb_build_object(
        'to', jsonb_build_array(jsonb_build_object('email', s.email, 'name', s.first_name || ' ' || s.last_name)))),
      'from', jsonb_build_object('email', 'alerts@whatscrackin.us', 'name', 'Liebation'),
      'reply_to', jsonb_build_object('email', 'aperry@crackem.beer', 'name', 'Aubrey'),
      'subject', 'You''re on the Liebation list',
      'headers', jsonb_build_object('List-Unsubscribe', '<' || unsub || '>'),
      'content', jsonb_build_array(
        jsonb_build_object('type', 'text/plain', 'value', body),
        jsonb_build_object('type', 'text/html', 'value', html))));
exception when others then
  raise warning 'dc_pilot_send_confirmation failed: %', sqlerrm;  -- an email problem never blocks a signup
end;
$$;
revoke execute on function dc_pilot_send_confirmation(uuid) from public, anon, authenticated;

create or replace function dc_pilot_signup(p_first_name text, p_last_name text, p_email text, p_phone_type text,
                                           p_is_21 boolean, p_email_consent boolean, p_source text,
                                           p_website text default null)
returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  fn text := left(regexp_replace(trim(coalesce(p_first_name, '')), '\s+', ' ', 'g'), 60);
  ln text := left(regexp_replace(trim(coalesce(p_last_name, '')), '\s+', ' ', 'g'), 60);
  em text := lower(trim(coalesce(p_email, '')));
  ph text := lower(trim(coalesce(p_phone_type, '')));
  src text := left(regexp_replace(lower(trim(coalesce(p_source, ''))), '[^a-z0-9_-]', '', 'g'), 40);
  ip text := md5('dc_pilot/' || dc_request_ip());
  errs jsonb := '{}';
  new_id uuid;
begin
  -- Honeypot: people never see this field. Look successful, save nothing.
  if nullif(trim(coalesce(p_website, '')), '') is not null then
    return jsonb_build_object('ok', true);
  end if;

  -- Rate limit: 20 tries per IP per 10 minutes. Higher than a typical form limit because a
  -- taproom full of people can share one Wi-Fi or one carrier IP.
  delete from dc_pilot_attempts where at < now() - interval '1 day';
  if (select count(*) from dc_pilot_attempts where ip_hash = ip and at > now() - interval '10 minutes') >= 20 then
    return jsonb_build_object('ok', false, 'reason', 'rate_limited');
  end if;
  insert into dc_pilot_attempts (ip_hash) values (ip);

  if fn = '' then errs := errs || '{"first_name": "Add your first name."}'; end if;
  if ln = '' then errs := errs || '{"last_name": "Add your last name."}'; end if;
  if em = '' then
    errs := errs || '{"email": "Add your email."}';
  elsif length(em) > 254 or em !~ '^[^@\s]+@[^@\s]+\.[a-z]{2,}$' then
    errs := errs || '{"email": "That email doesn''t look right."}';
  end if;
  if ph not in ('ios', 'android') then errs := errs || '{"phone_type": "Pick iPhone or Android."}'; end if;
  if p_is_21 is not true then errs := errs || '{"is_21": "You need to be 21 or older to play."}'; end if;
  if p_email_consent is not true then
    errs := errs || '{"email_consent": "Check this so we can email you about game nights."}';
  end if;
  if errs <> '{}' then return jsonb_build_object('ok', false, 'reason', 'invalid', 'fields', errs); end if;

  insert into dc_pilot_signups (first_name, last_name, email, phone_type, is_21, email_consent, source, venue_id)
  values (fn, ln, em, ph, true, true, coalesce(nullif(src, ''), 'direct'),
          (select id from venues where id = 'toll-road'))
  on conflict (email) do nothing
  returning id into new_id;

  -- Only a brand-new signup gets an email; a repeat looks exactly the same to the page.
  if new_id is not null then perform dc_pilot_send_confirmation(new_id); end if;
  return jsonb_build_object('ok', true);
end;
$$;
revoke execute on function dc_pilot_signup(text, text, text, text, boolean, boolean, text, text) from public;
grant execute on function dc_pilot_signup(text, text, text, text, boolean, boolean, text, text) to anon, authenticated;

-- The unsubscribe link in the email. The token is the only thing that grants anything.
create or replace function dc_pilot_unsubscribe(p_token text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
begin
  update dc_pilot_signups set unsubscribed_at = coalesce(unsubscribed_at, now())
   where unsubscribe_token::text = lower(trim(coalesce(p_token, '')));
  return jsonb_build_object('ok', found);
end;
$$;
revoke execute on function dc_pilot_unsubscribe(text) from public;
grant execute on function dc_pilot_unsubscribe(text) to anon, authenticated;

-- Admin list: every signup, newest first, plus counts. Admins only.
create or replace function dc_pilot_admin() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  return jsonb_build_object(
    'total', (select count(*) from dc_pilot_signups),
    'by_phone', (select coalesce(jsonb_object_agg(phone_type, n), '{}') from
                  (select phone_type, count(*) n from dc_pilot_signups group by 1) x),
    'by_status', (select coalesce(jsonb_object_agg(status, n), '{}') from
                  (select status, count(*) n from dc_pilot_signups group by 1) x),
    'by_source', (select coalesce(jsonb_object_agg(source, n), '{}') from
                  (select source, count(*) n from dc_pilot_signups group by 1) x),
    'unsubscribed', (select count(*) from dc_pilot_signups where unsubscribed_at is not null),
    'rows', (select coalesce(jsonb_agg(jsonb_build_object(
               'created_at', created_at, 'first_name', first_name, 'last_name', last_name,
               'email', email, 'phone_type', phone_type, 'source', source, 'status', status,
               'invited_night_id', invited_night_id, 'unsubscribed_at', unsubscribed_at)
             order by created_at desc), '[]') from dc_pilot_signups));
end;
$$;
revoke execute on function dc_pilot_admin() from public, anon;
grant execute on function dc_pilot_admin() to authenticated;
