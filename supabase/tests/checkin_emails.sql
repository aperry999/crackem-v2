\set ON_ERROR_STOP 1
-- email_aubrey stub records calls
create table if not exists sent_test (subject text, body text);
truncate sent_test;
create or replace function email_aubrey(p_subject text, p_body text) returns void language sql as $$ insert into sent_test values (p_subject, p_body) $$;
delete from checkins where venue_id = 'oh1';
insert into checkins (user_id, venue_id, status, dwell_from, confirmed_at) values ('44444444-4444-4444-4444-444444444444','oh1','pending', now(), null);
select count(*) as after_pending from sent_test;
update checkins set status = 'confirmed', confirmed_at = now() where venue_id = 'oh1';
select count(*) as after_confirm from sent_test;
update checkins set confirmed_at = now() where venue_id = 'oh1';
select count(*) as after_other_update from sent_test;
insert into checkins (user_id, venue_id, status, source) values ('44444444-4444-4444-4444-444444444444','oh1','confirmed','bubble_import');
select count(*) as after_import from sent_test;
update app_config set value = 'off' where key = 'checkin_emails';
insert into checkins (user_id, venue_id, status, confirmed_at) values ('22222222-2222-2222-2222-222222222222','oh1','confirmed', now());
select count(*) as after_off from sent_test;
update app_config set value = 'on' where key = 'checkin_emails';
select subject, body from sent_test;
