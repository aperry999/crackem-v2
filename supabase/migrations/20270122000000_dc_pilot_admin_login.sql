-- Admin sign-in for crackem.us/liebation/admin without Supabase Auth email (Aubrey, Dec 16).
-- The Auth "sign in with a code" email for existing accounts never reached Aubrey's Gmail, while
-- SendGrid mail from the database (email_aubrey, to aperry@crackem.beer) arrives fine. So the page
-- asks the database to email a 6-digit code to that inbox, trades the code for a 12-hour session
-- token, and reads the signup list with the token. Only whoever reads aperry@crackem.beer gets in.

create table if not exists dc_admin_codes (
  id         bigint generated always as identity primary key,
  code_hash  text not null,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  tries      int not null default 0,
  used_at    timestamptz
);
alter table dc_admin_codes enable row level security;
revoke all on dc_admin_codes from anon, authenticated;

create table if not exists dc_admin_sessions (
  token_hash text primary key,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null
);
alter table dc_admin_sessions enable row level security;
revoke all on dc_admin_sessions from anon, authenticated;

create or replace function dc_hash(p text) returns text
language sql immutable set search_path = public as $$
  select encode(sha256(convert_to('dc_admin/' || coalesce(p, ''), 'UTF8')), 'hex');
$$;
revoke execute on function dc_hash(text) from public, anon, authenticated;

-- Email a fresh code to Aubrey. At most 5 an hour; a new code replaces any unused one.
create or replace function dc_admin_send_code() returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  code text := lpad((floor(random() * 1000000))::int::text, 6, '0');
begin
  if (select count(*) from dc_admin_codes where created_at > now() - interval '1 hour') >= 5 then
    return jsonb_build_object('ok', false, 'reason', 'too_many');
  end if;
  update dc_admin_codes set used_at = now() where used_at is null;
  insert into dc_admin_codes (code_hash, expires_at) values (dc_hash(code), now() + interval '10 minutes');
  perform email_aubrey('Liebation admin code: ' || code,
    'Your code for crackem.us/liebation/admin is ' || code || E'.\n\nIt works once, for 10 minutes. '
    || 'If you didn''t ask for it, ignore this email.');
  return jsonb_build_object('ok', true);
end;
$$;
revoke execute on function dc_admin_send_code() from public;
grant execute on function dc_admin_send_code() to anon, authenticated;

-- Trade the code for a session token. Five wrong tries burn the code.
create or replace function dc_admin_verify(p_code text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  c dc_admin_codes;
  token text;
begin
  select * into c from dc_admin_codes
   where used_at is null and expires_at > now() order by id desc limit 1 for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'expired'); end if;
  if c.code_hash <> dc_hash(regexp_replace(coalesce(p_code, ''), '\D', '', 'g')) then
    update dc_admin_codes set tries = tries + 1,
                              used_at = case when tries + 1 >= 5 then now() end
     where id = c.id;
    return jsonb_build_object('ok', false, 'reason', 'wrong');
  end if;
  update dc_admin_codes set used_at = now() where id = c.id;
  delete from dc_admin_sessions where expires_at < now();
  token := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  insert into dc_admin_sessions (token_hash, expires_at) values (dc_hash(token), now() + interval '12 hours');
  return jsonb_build_object('ok', true, 'token', token, 'expires_in', 12 * 3600);
end;
$$;
revoke execute on function dc_admin_verify(text) from public;
grant execute on function dc_admin_verify(text) to anon, authenticated;

-- The signup list for a signed-in session (same shape as dc_pilot_admin()).
create or replace function dc_pilot_admin_list(p_session text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not exists (select 1 from dc_admin_sessions
                  where token_hash = dc_hash(p_session) and expires_at > now()) then
    raise exception 'not allowed';
  end if;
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
revoke execute on function dc_pilot_admin_list(text) from public;
grant execute on function dc_pilot_admin_list(text) to anon, authenticated;
