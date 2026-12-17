-- Liebation pilot confirmation email moves to MailerLite (Aubrey, Dec 17).
-- A NEW signup (not a repeat email) is added to MailerLite group 207118992459957652 by the
-- Edge Function dc-pilot-mailerlite (Edge secret MAILERLITE_API_KEY); joining that group starts
-- the automation "Liebation pilot – signup confirmation", which sends the email. The browser never
-- calls MailerLite. If the call fails, the signup row stays, the visitor still sees success, and
-- the error is kept on the row; a job every 10 minutes retries rows not yet synced (up to 5 tries).
-- The SendGrid confirmation (and its unsubscribe link) is no longer sent: MailerLite adds its own
-- unsubscribe link and handles opt-outs.

alter table dc_pilot_signups add column if not exists mailerlite_synced boolean not null default false;
alter table dc_pilot_signups add column if not exists mailerlite_attempts int not null default 0;
alter table dc_pilot_signups add column if not exists mailerlite_error text;
alter table dc_pilot_signups add column if not exists mailerlite_synced_at timestamptz;

-- Ask the Edge Function to sync one signup (p_id) or every pending one (null).
create or replace function dc_pilot_ml_kick(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform net.http_post(url := 'https://dxdeqsoixtrbxyyhefdg.supabase.co/functions/v1/dc-pilot-mailerlite',
                        headers := '{"Content-Type": "application/json"}'::jsonb,
                        body := case when p_id is null then '{}'::jsonb else jsonb_build_object('id', p_id) end);
exception when others then
  raise warning 'dc_pilot_ml_kick failed: %', sqlerrm;    -- never blocks a signup; the retry job picks it up
end;
$$;
revoke execute on function dc_pilot_ml_kick(uuid) from public, anon, authenticated;

-- Fires only for rows actually inserted, so a repeat signup (on conflict do nothing) sends nothing.
create or replace function dc_pilot_ml_on_insert() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform dc_pilot_ml_kick(new.id);
  return new;
end;
$$;
drop trigger if exists dc_pilot_ml_on_insert on dc_pilot_signups;
create trigger dc_pilot_ml_on_insert after insert on dc_pilot_signups
  for each row execute function dc_pilot_ml_on_insert();

-- Every 10 minutes: retry signups that didn't reach MailerLite.
create or replace function dc_pilot_ml_retry() returns int
language plpgsql security definer set search_path = public as $$
declare
  n int;
begin
  select count(*) into n from dc_pilot_signups
   where not mailerlite_synced and mailerlite_attempts < 5 and unsubscribed_at is null
     and created_at < now() - interval '2 minutes';
  if n > 0 then perform dc_pilot_ml_kick(null); end if;
  return n;
end;
$$;
revoke execute on function dc_pilot_ml_retry() from public, anon, authenticated;
select cron.unschedule('dc-pilot-mailerlite-retry') where exists (select 1 from cron.job where jobname = 'dc-pilot-mailerlite-retry');
select cron.schedule('dc-pilot-mailerlite-retry', '*/10 * * * *', 'select public.dc_pilot_ml_retry()');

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
begin
  -- Honeypot: people never see this field. Look successful, save nothing.
  if nullif(trim(coalesce(p_website, '')), '') is not null then
    return jsonb_build_object('ok', true);
  end if;

  -- Rate limit: 20 tries per IP per 10 minutes (a taproom can share one Wi-Fi or carrier IP).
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

  -- A new row starts the MailerLite sync (trigger dc_pilot_ml_on_insert); a repeat email inserts
  -- nothing and looks exactly the same to the page.
  insert into dc_pilot_signups (first_name, last_name, email, phone_type, is_21, email_consent, source, venue_id)
  values (fn, ln, em, ph, true, true, coalesce(nullif(src, ''), 'direct'),
          (select id from venues where id = 'toll-road'))
  on conflict (email) do nothing;
  return jsonb_build_object('ok', true);
end;
$$;
