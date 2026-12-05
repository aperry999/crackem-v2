-- Badges. Run against a scratch DB with all migrations applied (auth.uid() reads test.uid).
\set ON_ERROR_STOP 1
insert into markets (id, name, state) values ('bcity','Badge City','FL'), ('us-central','US Central',null), ('test','Test',null)
  on conflict (id) do nothing;
insert into auth.users values ('b1111111-1111-1111-1111-111111111111','b1@x'), ('b2222222-2222-2222-2222-222222222222','b2@x')
  on conflict do nothing;
insert into profiles (id, bubble_id) values ('b1111111-1111-1111-1111-111111111111','bub-1') on conflict do nothing;
insert into venues (id, market_id, name, state) values
  ('b1','bcity','One','FL'), ('b2','bcity','Two','FL'),
  ('k1','us-central','KC One','MO'), ('t1','us-central','Tex One','TX'),
  ('x1','us-central','Closed One','KS');
-- a test brewery that must never count
insert into venues (id, market_id, name, state, test_owner) values ('tst','test','My Test','GA','b1111111-1111-1111-1111-111111111111');

\echo flag off: nothing
select set_config('test.uid','b1111111-1111-1111-1111-111111111111', false);
select my_badges() is null as hidden, new_badges() as none;
insert into flag_users (key, user_id) values ('badges','b1111111-1111-1111-1111-111111111111');

\echo Original only, title null (no check-ins)
select my_badges() - 'badges' as summary;

\echo check-ins: both city breweries + KC + Texas + test + one pending. City Closer, Road Tripper (FL MO TX = 3)
insert into checkins (user_id, venue_id, status, confirmed_at) values
 ('b1111111-1111-1111-1111-111111111111','b1','confirmed',now()),
 ('b1111111-1111-1111-1111-111111111111','b1','confirmed',now() - interval '2 days'),
 ('b1111111-1111-1111-1111-111111111111','b2','confirmed',now()),
 ('b1111111-1111-1111-1111-111111111111','k1','confirmed',now()),
 ('b1111111-1111-1111-1111-111111111111','t1','confirmed',now()),
 ('b1111111-1111-1111-1111-111111111111','tst','confirmed',now()),
 ('b1111111-1111-1111-1111-111111111111','x1','pending',null);
select k, n from jsonb_each_text(award_badges('b1111111-1111-1111-1111-111111111111')) e(k, n) order by k;
\echo new_badges shows them once, then empty
select jsonb_path_query_array(new_badges(), '$[*].key') as first_call;
select new_badges() as second_call;

\echo Fact Checker: 3 hours_right taps same venue same month count once; dogs agreed later counts; digest does not
insert into venue_reports (user_id, venue_id, kind, value, outcome) values
 ('b1111111-1111-1111-1111-111111111111','b1','hours_right',null,'applied'),
 ('b1111111-1111-1111-1111-111111111111','b1','hours_right',null,'applied'),
 ('b1111111-1111-1111-1111-111111111111','b2','hours_right',null,'applied'),
 ('b1111111-1111-1111-1111-111111111111','k1','dogs','welcome','digest'),
 ('b2222222-2222-2222-2222-222222222222','k1','dogs','welcome','applied'),
 ('b1111111-1111-1111-1111-111111111111','t1','dogs','patio_only','digest'),
 ('b1111111-1111-1111-1111-111111111111','t1','other',null,'digest'),
 ('b1111111-1111-1111-1111-111111111111','tst','hours_right',null,'applied');
select badge_counts('b1111111-1111-1111-1111-111111111111')->>'fact' as fact_expect_3;

\echo Heads Up: closure report 31 days old, venue closed, not reopened -> 1; a reopened one -> 0
update venues set status = 'reported_closed' where id = 'x1';
insert into venue_reports (user_id, venue_id, kind, outcome, created_at) values
 ('b1111111-1111-1111-1111-111111111111','x1','closed','hidden', now() - interval '31 days'),
 ('b1111111-1111-1111-1111-111111111111','k1','closed','hidden', now() - interval '40 days');
update venue_reports set reopened_at = now() - interval '35 days' where venue_id = 'k1' and kind = 'closed';
select badge_counts('b1111111-1111-1111-1111-111111111111')->>'heads' as heads_expect_1;

\echo Scout: added 8 days ago and active counts; 2 days ago or closed does not
insert into venues (id, market_id, name, added_by, created_at, status) values
 ('u-a','us-central','Added old','b1111111-1111-1111-1111-111111111111', now() - interval '8 days','active'),
 ('u-b','us-central','Added new','b1111111-1111-1111-1111-111111111111', now() - interval '2 days','active'),
 ('u-c','us-central','Added gone','b1111111-1111-1111-1111-111111111111', now() - interval '20 days','closed');
select badge_counts('b1111111-1111-1111-1111-111111111111')->>'scout' as scout_expect_1;

\echo City Closer drops off the count when a new brewery opens, but the badge stays
insert into venues (id, market_id, name, state) values ('b3','bcity','Three','FL');
select badge_counts('b1111111-1111-1111-1111-111111111111')->>'city' as city_count_now_0;
select (select level from user_badges where user_id = 'b1111111-1111-1111-1111-111111111111' and badge_key = 'city') as still_level_1;

\echo Insider: answers at 2 venues (not_sure and hours flag ignored)
insert into attribute_reports (user_id, venue_id, attribute, value) values
 ('b1111111-1111-1111-1111-111111111111','b1','na_beer','yes'),
 ('b1111111-1111-1111-1111-111111111111','b1','kitchen','no'),
 ('b1111111-1111-1111-1111-111111111111','b2','na_beer','not_sure'),
 ('b1111111-1111-1111-1111-111111111111','k1','hours_wrong','flagged'),
 ('b1111111-1111-1111-1111-111111111111','t1','mocktails','yes');
select badge_counts('b1111111-1111-1111-1111-111111111111')->>'insider' as insider_expect_2;

\echo Explorer level 1 at 5 breweries, title Local; Spin badge inactive so hidden
insert into venues (id, market_id, name, state) values ('k2','us-central','KC Two','MO');
insert into checkins (user_id, venue_id, status, confirmed_at) values ('b1111111-1111-1111-1111-111111111111','k2','confirmed',now());
select m->>'title' as title, m->>'breweries' as breweries, m->>'earned' as earned, m->>'total' as total
  from my_badges() m;
select b->>'key' as key, b->>'level' as level, b->>'count' as count, b->>'new' as new
  from jsonb_array_elements(my_badges()->'badges') b order by b->>'key';
select mark_badges_seen();
select count(*) as unseen_after_mark from user_badges where user_id = 'b1111111-1111-1111-1111-111111111111' and seen_at is null;

\echo b2 has no flag: hidden
select set_config('test.uid','b2222222-2222-2222-2222-222222222222', false);
select my_badges() is null as b2_hidden;
