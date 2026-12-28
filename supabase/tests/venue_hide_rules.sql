-- Automatic closed-venue rules (migration 20270125000000_venue_hide_rules.sql, changed Dec 27 in
-- 20270202000000_hide_rules_no_review.sql: no review list, no nightly cap, duplicate rule).
-- Run on the scratch DB after the migrations; everything is rolled back at the end.
-- Each check raises an error when it fails, so a clean run ends with "ALL PASSED".
\set ON_ERROR_STOP 1
begin;
create function pg_temp.ok(c boolean, msg text) returns void language plpgsql as $$
begin if c is not true then raise exception 'FAIL: %', msg; end if; raise notice 'ok: %', msg; end $$;
create function pg_temp.hidden_ids(r jsonb, k text) returns text[] language sql as $$
  select coalesce(array_agg(x->>'id' order by x->>'id'), '{}') from jsonb_array_elements(r->k) x where x->>'id' like 'ov-ht%' $$;
create function pg_temp.mk(id text, web text default 'https://example-brew.com', ig text default null) returns void language sql as $$
  insert into venues (id, market_id, name, status, tier, website, instagram_handle, location)
  values (id, 'us-eastern', 'Test ' || id, 'active', 'listed', web, ig, st_setsrid(st_makepoint(-80 - (abs(hashtext(id)) % 1000) / 1000.0, 30 + (abs(hashtext(id || 'y')) % 1000) / 1000.0), 4326)::geography) $$;
create function pg_temp.at(id text, nm text, lon float, lat float, web text default 'https://example-brew.com', ig text default null) returns void language sql as $$
  insert into venues (id, market_id, name, status, tier, website, instagram_handle, location)
  values (id, 'us-eastern', nm, 'active', 'listed', web, ig, st_setsrid(st_makepoint(lon, lat), 4326)::geography) $$;
create function pg_temp.flag(id text, k text, d text default 'site says so') returns void language sql as $$
  insert into venue_site_flags (venue_id, kind, detail, url) values (id, k, d, 'https://example-brew.com') $$;

-- The test user that owns, checks in and adds venues below (a fresh scratch DB has none).
insert into auth.users values ('99999999-9999-9999-9999-999999999999','aperry@crackem.beer') on conflict do nothing;
-- Keep this test's venues apart from anything already in the scratch DB.
update flags set enabled = false where key = 'auto_hide_venues';
update venues set status = 'removed' where id like 'ov-%' and id not like 'ov-ht%';

-- One venue per rule.
select pg_temp.mk('ov-ht-closed');    select pg_temp.flag('ov-ht-closed', 'closed', 'Taproom is now closed as of November 30, 2026');
select pg_temp.mk('ov-ht-gamble');    select pg_temp.flag('ov-ht-gamble', 'gambling_site', 'PLAYKING88');
select pg_temp.mk('ov-ht-parked');    select pg_temp.flag('ov-ht-parked', 'parked_domain', 'Domain registration has expired');
select pg_temp.mk('ov-ht-noweb', null, null);
select pg_temp.mk('ov-ht-dead7');
update venues set site_check = '{"error":"HTTP 404","counted":true,"counted_fails":2,"first_failed_at":"2027-01-01","last_failed_at":"2027-01-08"}' where id = 'ov-ht-dead7';
-- Since Dec 27 also hidden: unreachable flag with Instagram, other_business, moved, closed_unclear.
-- Not hidden: 6 days apart, unreachable flag alone (no Instagram, dates not 7 days apart).
select pg_temp.mk('ov-ht-dead6');
update venues set site_check = '{"error":"HTTP 404","counted":true,"counted_fails":2,"first_failed_at":"2027-01-01","last_failed_at":"2027-01-07"}' where id = 'ov-ht-dead6';
select pg_temp.mk('ov-ht-unflag');   select pg_temp.flag('ov-ht-unflag', 'unreachable', 'web address no longer exists');
select pg_temp.mk('ov-ht-deadig', 'https://example-brew.com', 'deadig');
update venues set site_check = '{"error":"HTTP 404","counted":true,"counted_fails":2,"first_failed_at":"2027-01-01","last_failed_at":"2027-01-09"}' where id = 'ov-ht-deadig';
select pg_temp.flag('ov-ht-deadig', 'unreachable', 'HTTP 404 (2 visits in a row)');
select pg_temp.mk('ov-ht-other');  select pg_temp.flag('ov-ht-other', 'other_business', 'RAJASLOTJP on speedraceway.com');
select pg_temp.mk('ov-ht-moved');  select pg_temp.flag('ov-ht-moved', 'moved', 'moved to Columbus');
select pg_temp.mk('ov-ht-unclr');  select pg_temp.flag('ov-ht-unclr', 'closed_unclear', 'Our OG taproom is permanently closed');
select pg_temp.flag('ov-ht-closed', 'ig_guess', 'maybe @closedbrew');   -- hiding never resolves ig_guess

-- Duplicate rule (Dec 27): same first word (a leading "The" ignored), within 75 m.
-- The richer listing stays: website + Instagram + hours beats website only.
select pg_temp.at('ov-ht-dupa', 'Lumen Brewing', -100, 40, 'https://lumen.example', 'lumenbrew');
update venues set hours = '{"mon":[["12:00","20:00"]]}', hours_source = 'website' where id = 'ov-ht-dupa';
select pg_temp.at('ov-ht-dupb', 'The Lumen Brewing Co', -100.00035, 40);           -- ~30 m away
select pg_temp.at('ov-ht-dupfar', 'Lumen Taproom', -100.0045, 40);                 -- ~380 m away: kept
select pg_temp.at('ov-ht-dupother', 'Halo Brewing', -100.0002, 40.0001);            -- next door, other name: kept
-- Two equal listings: the lower id stays.
select pg_temp.at('ov-ht-eq1', 'Pine Ale House', -101, 40);
select pg_temp.at('ov-ht-eq2', 'Pine Taproom', -101.0003, 40);
-- A venue with an open moved flag can't be the one kept, so its poorer twin stays.
select pg_temp.at('ov-ht-bk1', 'Oak Hollow Brewing', -102, 40, 'https://oak.example', 'oakhollow');
select pg_temp.flag('ov-ht-bk1', 'moved', 'we moved to Main St');
select pg_temp.at('ov-ht-bk2', 'Oak Hollow', -102.0002, 40);

-- Never-hide conditions: each venue would meet a rule (no website, no Instagram) but is protected.
select pg_temp.mk('u-ht-person', null, null);
select pg_temp.mk('ov-ht-test', null, null);    update venues set test_owner = '99999999-9999-9999-9999-999999999999' where id = 'ov-ht-test';
select pg_temp.mk('ov-ht-added', null, null);   update venues set added_by = '99999999-9999-9999-9999-999999999999' where id = 'ov-ht-added';
select pg_temp.mk('ov-ht-conn', null, null);    update venues set tier = 'connected' where id = 'ov-ht-conn';
select pg_temp.mk('ov-ht-ci', null, null);
insert into checkins (user_id, venue_id, status) values ('99999999-9999-9999-9999-999999999999', 'ov-ht-ci', 'pending');
select pg_temp.mk('ov-ht-arr', null, null);
insert into arrivals (user_id, venue_id, arrived_at) values ('99999999-9999-9999-9999-999999999999', 'ov-ht-arr', now());
select pg_temp.mk('ov-ht-event', null, null);
insert into events (id, venue_id, market_id, title, event_date, source)
values ('ht-ev', 'ov-ht-event', 'us-eastern', 'Trivia', current_date + 3, 'test');
select pg_temp.mk('ov-ht-pastev', null, null);   -- a past event doesn't protect
insert into events (id, venue_id, market_id, title, event_date, source)
values ('ht-ev2', 'ov-ht-pastev', 'us-eastern', 'Old trivia', current_date - 30, 'test');
select pg_temp.mk('ov-ht-bemail', null, null);  update venues set admin_email = 'a@b.co', admin_email_source = 'brewery' where id = 'ov-ht-bemail';
select pg_temp.mk('ov-ht-bhours', null, null);  update venues set hours = '{"mon":[["12:00","20:00"]]}', hours_source = 'brewery' where id = 'ov-ht-bhours';
select pg_temp.mk('ov-ht-chours', null, null);  update venues set hours = '{"mon":[["12:00","20:00"]]}', hours_source = 'crackem' where id = 'ov-ht-chours';
select pg_temp.mk('ov-ht-person', null, null);  update venues set overrides = '{"status":"active"}' where id = 'ov-ht-person';
select pg_temp.mk('ov-ht-reopen', null, null);  update venues set reopened_at = now() - interval '200 days' where id = 'ov-ht-reopen';

\echo -- flag off: preview only, nothing written
create temp table before as select id, status, overrides from venues where id like '%-ht-%';
select apply_hide_rules(false, 300) as r \gset
select pg_temp.ok((:'r'::jsonb)->>'mode' = 'preview', 'flag off runs as a preview');
select pg_temp.ok(pg_temp.hidden_ids(:'r'::jsonb, 'would_hide')
  = array['ov-ht-bk1','ov-ht-closed','ov-ht-dead7','ov-ht-deadig','ov-ht-dupb','ov-ht-eq2','ov-ht-gamble',
          'ov-ht-moved','ov-ht-noweb','ov-ht-other','ov-ht-parked','ov-ht-pastev','ov-ht-unclr'],
  'would hide one venue per rule, the past-event one, and the duplicates: '
  || array_to_string(pg_temp.hidden_ids(:'r'::jsonb, 'would_hide'), ','));
select pg_temp.ok((select string_agg(x->>'id' || '=' || (x->>'rule'), ',' order by x->>'id') from jsonb_array_elements((:'r'::jsonb)->'would_hide') x
                    where x->>'id' in ('ov-ht-bk1','ov-ht-deadig','ov-ht-dupb','ov-ht-eq2','ov-ht-moved','ov-ht-other','ov-ht-unclr'))
  = 'ov-ht-bk1=moved,ov-ht-deadig=site_unreachable,ov-ht-dupb=duplicate,ov-ht-eq2=duplicate,ov-ht-moved=moved,ov-ht-other=other_business,ov-ht-unclr=closed_unclear',
  'new rule names');
select pg_temp.ok(exists (select 1 from jsonb_array_elements((:'r'::jsonb)->'would_hide') x
                           where x->>'id' = 'ov-ht-dupb' and x->>'evidence' like 'same spot as Lumen Brewing (ov-ht-dupa)%'),
  'duplicate: the richer listing is the one kept');
select pg_temp.ok(exists (select 1 from jsonb_array_elements((:'r'::jsonb)->'would_hide') x
                           where x->>'id' = 'ov-ht-eq2' and x->>'evidence' like 'same spot as Pine Ale House (ov-ht-eq1)%'),
  'duplicate: of two equal listings the lower id stays');
select pg_temp.ok(not exists (select 1 from venues v join before b using (id)
                               where (v.status, v.overrides) is distinct from (b.status, b.overrides)),
  'flag off: nothing written to venues');
select pg_temp.ok(not exists (select 1 from venue_site_flags where venue_id like 'ov-ht%' and resolved_at is not null),
  'flag off: no flags resolved');
select pg_temp.ok((select array_agg(x->>'id') from jsonb_array_elements((:'r'::jsonb)->'review') x where x->>'id' like 'ov-ht%')
  = array['ov-ht-unflag'], 'only the unreachable flag that doesn''t qualify yet is left over (the email shows a count)');
select pg_temp.ok(exists (select 1 from jsonb_array_elements((:'r'::jsonb)->'would_hide') x
                           where x->>'id' = 'ov-ht-dead7' and x->>'rule' = 'site_unreachable'
                             and x->>'evidence' like 'HTTP 404 (failed 2027-01-01 and 2027-01-08)'), 'unreachable evidence has the dates');

\echo -- p_dry_run true writes nothing even with the flag on
update flags set enabled = true where key = 'auto_hide_venues';
select apply_hide_rules(true, 300) as r \gset
select pg_temp.ok((:'r'::jsonb)->>'mode' = 'preview' and (select count(*) from venues where status = 'auto_hidden' and id like 'ov-ht%') = 0,
  'p_dry_run => preview');

\echo -- live, and p_max no longer blocks hiding (13 matches, p_max 5)
select apply_hide_rules(false, 5) as r \gset
select pg_temp.ok(not ((:'r'::jsonb)->>'over_limit')::boolean, 'over_limit is always false');
select pg_temp.ok(pg_temp.hidden_ids(:'r'::jsonb, 'hidden')
  = array['ov-ht-bk1','ov-ht-closed','ov-ht-dead7','ov-ht-deadig','ov-ht-dupb','ov-ht-eq2','ov-ht-gamble',
          'ov-ht-moved','ov-ht-noweb','ov-ht-other','ov-ht-parked','ov-ht-pastev','ov-ht-unclr'],
  'live hides all 13 even with p_max 5');
select pg_temp.ok((select count(*) from venues where id in ('ov-ht-dupa','ov-ht-dupfar','ov-ht-dupother','ov-ht-eq1','ov-ht-bk2')
                     and status = 'active') = 5, 'kept: the richer twin, the far one, the other name, the lower id, the flagged one''s twin');
select pg_temp.ok((select bool_and(status = 'auto_hidden' and overrides->>'status' = 'auto_hidden'
                                   and overrides->>'hidden_at' = to_char((now() at time zone 'America/New_York')::date, 'YYYY-MM-DD'))
                     from venues where id in ('ov-ht-closed','ov-ht-dead7','ov-ht-gamble','ov-ht-noweb','ov-ht-parked')),
  'saved in the Dec 18 format');
select pg_temp.ok((select string_agg(id || '=' || (overrides->>'hidden_rule'), ',' order by id) from venues
                    where id in ('ov-ht-closed','ov-ht-dead7','ov-ht-gamble','ov-ht-noweb','ov-ht-parked'))
  = 'ov-ht-closed=site_says_closed,ov-ht-dead7=site_unreachable,ov-ht-gamble=gambling_site,ov-ht-noweb=no_website_no_instagram,ov-ht-parked=parked_domain',
  'rule names');
select pg_temp.ok((select count(*) from venue_site_flags where venue_id in ('ov-ht-closed','ov-ht-gamble','ov-ht-parked','ov-ht-other','ov-ht-moved','ov-ht-unclr','ov-ht-deadig','ov-ht-bk1')
                     and kind <> 'ig_guess' and resolved_at is not null and resolution = 'auto_hidden') = 8, 'hidden venues'' flags resolved auto_hidden');
select pg_temp.ok((select resolved_at is null from venue_site_flags where venue_id = 'ov-ht-closed' and kind = 'ig_guess'), 'ig_guess left open');
select pg_temp.ok((select resolved_at is null from venue_site_flags where venue_id = 'ov-ht-unflag'), 'a venue not hidden keeps its flag');
select pg_temp.ok((select count(*) from venues where id like '%-ht-%' and status = 'active'
                     and id not in (select x->>'id' from jsonb_array_elements((:'r'::jsonb)->'hidden') x)) =
                  (select count(*) from venues where id like '%-ht-%'
                     and id not in (select x->>'id' from jsonb_array_elements((:'r'::jsonb)->'hidden') x)),
  'every protected venue still active');

\echo -- twice changes nothing
create temp table after1 as select id, status, overrides, updated_at from venues where id like '%-ht-%';
select apply_hide_rules(false, 300) as r \gset
select pg_temp.ok(jsonb_array_length((:'r'::jsonb)->'hidden') = 0 and jsonb_array_length((:'r'::jsonb)->'restored') = 0, 'second run: nothing to do');
select pg_temp.ok(not exists (select 1 from venues v join after1 a using (id)
                               where (v.status, v.overrides, v.updated_at) is distinct from (a.status, a.overrides, a.updated_at)),
  'second run wrote nothing');

\echo -- an Overture import does not bring a hidden venue back
select upsert_overture_venues(jsonb_build_array(jsonb_build_object(
  'id','ov-ht-closed','overture_id','x1','name','Test ov-ht-closed','address','1 Main','town','T','website','https://example-brew.com',
  'instagram',null,'lat',30.5,'lon',-80.5,'market_id','us-eastern','closed',false,'state','FL')));
select pg_temp.ok((select status from venues where id = 'ov-ht-closed') = 'auto_hidden', 'import keeps it hidden');

\echo -- a venue hidden for no website gets one from an import: restored
select upsert_overture_venues(jsonb_build_array(jsonb_build_object(
  'id','ov-ht-noweb','overture_id','x2','name','Test ov-ht-noweb','address','2 Main','town','T','website','https://found-it.com',
  'instagram',null,'lat',30.6,'lon',-80.6,'market_id','us-eastern','closed',false,'state','FL')));
select pg_temp.ok((select status from venues where id = 'ov-ht-noweb') = 'auto_hidden', 'still hidden until the rules run');
select apply_hide_rules(false, 300) as r \gset
select pg_temp.ok(pg_temp.hidden_ids(:'r'::jsonb, 'restored') = array['ov-ht-noweb'], 'listed as restored');
select pg_temp.ok((select status = 'active' and not (overrides ? 'status') and not (overrides ? 'hidden_rule') and not (overrides ? 'hidden_at')
                     from venues where id = 'ov-ht-noweb'), 'restored: active, override keys gone');
select pg_temp.ok((select count(*) from venues where id = 'ov-ht-noweb' and status = 'active') = 1
                  and jsonb_array_length((apply_hide_rules(false, 300))->'hidden') = 0, 'and not hidden again');

\echo -- someone adds a hidden brewery: it comes back, no duplicate, reopened, email
-- The scratch DB's email_aubrey writes to sent_test instead of SendGrid.
select set_config('test.uid', '11111111-1111-1111-1111-111111111111', true);
select add_venue('Test ov-ht-gamble', st_y(location::geometry), st_x(location::geometry)) as a from venues where id = 'ov-ht-gamble' \gset
select pg_temp.ok((:'a'::jsonb)->>'venue_id' = 'ov-ht-gamble' and ((:'a'::jsonb)->>'existing')::boolean, 'add_venue matched the hidden venue');
select pg_temp.ok((select status = 'active' and reopened_at is not null and not (overrides ? 'hidden_rule') from venues where id = 'ov-ht-gamble'),
  'active and reopened');
select pg_temp.ok((select count(*) from venues where name = 'Test ov-ht-gamble') = 1, 'no duplicate');
select pg_temp.ok(exists (select 1 from sent_test s where to_jsonb(s)::text like '%Crackem: hidden brewery brought back: Test ov-ht-gamble%'),
  'Aubrey emailed');
select pg_temp.ok(not exists (select 1 from jsonb_array_elements(apply_hide_rules(false, 300)->'hidden') x where x->>'id' = 'ov-ht-gamble'),
  'a reopened venue is never hidden again');

\echo -- an admin can still set a hidden venue to Open
insert into auth.users values ('99999999-9999-9999-9999-999999999999','aperry@crackem.beer') on conflict do nothing;
insert into admins values ('99999999-9999-9999-9999-999999999999') on conflict do nothing;
select set_config('test.uid', '99999999-9999-9999-9999-999999999999', true);
select admin_update_venue('ov-ht-parked', '{"status":"active"}') is not null;
select pg_temp.ok((select status from venues where id = 'ov-ht-parked') = 'active', 'admin Open works on an auto_hidden venue');
select pg_temp.ok(not exists (select 1 from jsonb_array_elements(apply_hide_rules(false, 300)->'hidden') x where x->>'id' = 'ov-ht-parked'),
  'and the rules leave it alone (a person decided)');

\echo -- backfill queue: old nearly empty reads first, then never checked; counted failures back after 7 days
select pg_temp.mk('ov-ht-q-thin');  update venues set site_checked_at = now() - interval '2 days',
  site_check = '{"final":"https://x.com/","fit":[],"menu":false,"taps":false,"email":false,"hours":false,"instagram":""}' where id = 'ov-ht-q-thin';
select pg_temp.mk('ov-ht-q-thinok'); update venues set site_checked_at = now() - interval '2 days',
  site_check = '{"final":"https://x.com/","fit":[],"menu":false,"taps":false,"email":false,"hours":false,"instagram":"","rendered":true,"thin":true}' where id = 'ov-ht-q-thinok';
select pg_temp.mk('ov-ht-q-new');
select pg_temp.mk('ov-ht-q-fail8'); update venues set site_checked_at = now() - interval '8 days',
  site_check = '{"error":"HTTP 500","counted":true}' where id = 'ov-ht-q-fail8';
select pg_temp.mk('ov-ht-q-fail6'); update venues set site_checked_at = now() - interval '6 days',
  site_check = '{"error":"HTTP 500","counted":true}' where id = 'ov-ht-q-fail6';
select pg_temp.mk('ov-ht-q-403');   update venues set site_checked_at = now() - interval '8 days',
  site_check = '{"error":"HTTP 403","counted":false}' where id = 'ov-ht-q-403';
select pg_temp.mk('ov-ht-q-old');   update venues set site_checked_at = now() - interval '8 days',
  site_check = '{"error":"HTTP 404","fails":1}' where id = 'ov-ht-q-old';
select pg_temp.mk('ov-ht-q-ok60');  update venues set site_checked_at = now() - interval '60 days', site_check = '{"final":"https://x.com/","hours":true}' where id = 'ov-ht-q-ok60';
select pg_temp.mk('ov-ht-q-ok91');  update venues set site_checked_at = now() - interval '91 days', site_check = '{"final":"https://x.com/","hours":true}' where id = 'ov-ht-q-ok91';
update venues set site_checked_at = now() where id like 'ov-ht-%' and id not like 'ov-ht-q-%';
select string_agg(id, ',' order by n) as q from (select id, row_number() over () n from backfill_batch(100, null, 90) where id like 'ov-ht-q-%') x \gset
select pg_temp.ok(:'q' = 'ov-ht-q-thin,ov-ht-q-new,ov-ht-q-ok91,ov-ht-q-fail8,ov-ht-q-old', 'queue order: ' || :'q');

\echo -- backfill_save keep: hours left alone
update venues set hours = '{"mon":[["11:00","22:00"]]}', hours_source = 'website' where id = 'ov-ht-q-thin';
select backfill_save('[{"id":"ov-ht-q-thin","reachable":true,"keep":true,"check":{"url":"https://x.com","thin":true,"rendered":true},"flags":[]}]');
select pg_temp.ok((select hours is not null and hours_source = 'website' from venues where id = 'ov-ht-q-thin'), 'keep leaves hours');
select backfill_save('[{"id":"ov-ht-q-thin","reachable":true,"check":{"url":"https://x.com"},"flags":[{"kind":"moved","detail":"moved","url":"u"},{"kind":"gambling_site","detail":"g","url":"u"},{"kind":"closed_unclear","detail":"c","url":"u"}]}]');
select pg_temp.ok((select hours is null from venues where id = 'ov-ht-q-thin'), 'a normal read with no hours still clears website hours');
select pg_temp.ok((select count(*) from venue_site_flags where venue_id = 'ov-ht-q-thin' and resolved_at is null) = 3, 'new flag kinds accepted');

\echo ALL PASSED
rollback;
