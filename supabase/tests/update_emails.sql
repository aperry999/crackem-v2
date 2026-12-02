-- Run after community_updates.sql on a scratch DB with net/vault stubbed (net.sent records posts).
\set ON_ERROR_STOP 1
select set_config('test.uid','11111111-1111-1111-1111-111111111111', false);
\echo 1 no key yet: nothing sent
select suggest_update('ipb','other', null, 'Trivia moved to Wednesdays')->>'outcome';
select count(*) as sent from net.sent;
select set_alert_key('SG.test'); select set_alert_key('SG.test2');
select count(*) as keys from vault.secrets;
\echo 2 report and added brewery each send one email
select suggest_update('ipb','hours_wrong', null, 'Closes at 9 on Sundays')->>'outcome';
select add_venue('Email Test Brewing', 28.9, -81.9, '5 Oak St', 'Leesburg')->>'ok';
select body->>'subject' as subject, headers->>'Authorization' as auth from net.sent order by 1;
select body->'content'->0->>'value' from net.sent where body->>'subject' like '%added%';
