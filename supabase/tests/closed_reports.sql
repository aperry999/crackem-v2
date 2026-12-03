-- Run after community_updates.sql and update_emails.sql (net/vault stubbed; net.sent records posts).
\set ON_ERROR_STOP 1
insert into venues (id, market_id, name, location, website) values
 ('cr1','orlando','Gone Brewing', st_setsrid(st_makepoint(-81.36,28.55),4326)::geography, 'https://gone.example'),
 ('cr2','orlando','B2', st_setsrid(st_makepoint(-81.36,28.56),4326)::geography, null),
 ('cr3','orlando','B3', st_setsrid(st_makepoint(-81.36,28.57),4326)::geography, null),
 ('cr4','orlando','B4', st_setsrid(st_makepoint(-81.36,28.58),4326)::geography, null),
 ('cr5','orlando','B5', st_setsrid(st_makepoint(-81.36,28.59),4326)::geography, null);
delete from net.sent;
select set_config('test.uid','33333333-3333-3333-3333-333333333333', false);
\echo 1 first report hides it and emails support with the link
select suggest_update('cr1','closed', null, 'Sign on the door says closed')->>'outcome';
select status, overrides from venues where id='cr1';
select body->'personalizations'->0->'to'->0->>'email' as to_, body->>'subject' as subject from net.sent;
select position('crackem-support.pages.dev/reopen/?t=' || r.reopen_token in s.body->'content'->0->>'value') > 0 as has_link
  from net.sent s, venue_reports r where r.venue_id='cr1';
\echo 2 nightly load cannot put it back
update venues set status='active' where id='cr1';
select status from venues where id='cr1';
\echo 3 page info, bad token, then the button turns it on
select reopen_info(reopen_token) - 'reported_at' from venue_reports where venue_id='cr1';
select reopen_venue(gen_random_uuid());
select reopen_venue(reopen_token) from venue_reports where venue_id='cr1';
select status, overrides, reopened_at is not null as reopened from venues where id='cr1';
update venues set status='active' where id='cr1';
select status from venues where id='cr1';
select reopen_venue(reopen_token)->>'reason' as again from venue_reports where venue_id='cr1';
\echo 4 within 30 days of a reopen, one report emails but does not hide
select set_config('test.uid','11111111-1111-1111-1111-111111111111', false);
delete from net.sent;
select suggest_update('cr1','closed')->>'outcome';
select status from venues where id='cr1';
select body->'content'->0->>'value' like '%NOT hidden: support turned it back on%' as says_why from net.sent;
\echo 5 at most 3 hides per person a day
select suggest_update(id,'closed')->>'outcome' from (values ('cr2'),('cr3'),('cr4'),('cr5')) t(id);
select id, status from venues where id in ('cr2','cr3','cr4','cr5') order by id;
\echo 6 anon can use the page functions
select has_function_privilege('anon','reopen_venue(uuid)','execute') as anon_reopen,
       has_function_privilege('anon','reopen_info(uuid)','execute') as anon_info,
       has_function_privilege('anon','email_to(text,text,text)','execute') as anon_email;
