-- Tests for 20270122000000_dc_pilot_admin_login.sql (scratch DB, net.http_post logs to net.calls).
\set ON_ERROR_STOP 1
delete from net.calls; truncate dc_admin_codes, dc_admin_sessions;
set role anon;
\echo 1. send a code: one email to aperry@crackem.beer with the code in the subject
select dc_admin_send_code();
reset role;
select body->'personalizations'->0->'to'->0->>'email' as to_addr, body->>'subject' ~ '^Liebation admin code: \d{6}$' as subject_ok from net.calls;
\echo 2. wrong code, then right code -> token; the code works once
set role anon;
select dc_admin_verify('000000') ->> 'reason' as wrong;
reset role;
select substring(body->>'subject' from '\d{6}$') as code from net.calls order by id desc limit 1 \gset
set role anon;
select (dc_admin_verify(:'code') ->> 'ok') as right_code_ok \gset
select :'right_code_ok' as right_code_ok;
select dc_admin_verify(:'code') ->> 'reason' as reuse;
\echo 3. token reads the list; a bad token is refused
reset role;
delete from dc_admin_codes;
select dc_admin_send_code();
select substring(body->>'subject' from '\d{6}$') as code2 from net.calls order by id desc limit 1 \gset
set role anon;
select dc_admin_verify(:'code2') ->> 'token' as tok \gset
select (dc_pilot_admin_list(:'tok') ? 'rows') as list_ok;
\set ON_ERROR_STOP 0
select dc_pilot_admin_list('nope');
\echo 4. five wrong tries burn the code
reset role;
delete from dc_admin_codes;
select dc_admin_send_code();
select substring(body->>'subject' from '\d{6}$') as code3 from net.calls order by id desc limit 1 \gset
set role anon;
select dc_admin_verify('111111'), dc_admin_verify('111112'), dc_admin_verify('111113'), dc_admin_verify('111114'), dc_admin_verify('111115');
select dc_admin_verify(:'code3') ->> 'reason' as after_five_wrong;
\echo 5. at most 5 codes an hour (1 already sent in the last hour, so 4 of 6 go out)
reset role;
select count(*) filter (where (dc_admin_send_code())->>'ok' = 'true') as sent_of_6 from generate_series(1, 6);
\echo 6. anon cannot read the tables
set role anon;
select count(*) from dc_admin_codes;
select count(*) from dc_admin_sessions;
