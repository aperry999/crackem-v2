-- Liebrary review (migration 20270126000000_liebrary.sql). Scratch DB only; rolled back.
-- The digest emails through email_aubrey_csv, which on the scratch DB lands in net.sent (fake
-- SendGrid key). A clean run ends with "ALL PASSED".
\set ON_ERROR_STOP 1
begin;
create function pg_temp.ok(c boolean, msg text) returns void language plpgsql as $$
begin if c is not true then raise exception 'FAIL: %', msg; end if; raise notice 'ok: %', msg; end $$;
create function pg_temp.mail() returns jsonb language sql as $$ select body from net.sent where url like '%sendgrid%' order by ctid desc limit 1 $$;
create function pg_temp.csv() returns text language sql as $$
  select convert_from(decode(pg_temp.mail()->'attachments'->0->>'content', 'base64'), 'UTF8') $$;
create function pg_temp.sends() returns bigint language sql as $$ select count(*) from net.sent where url like '%sendgrid%' $$;
create function pg_temp.fails(sql text, msg text) returns void language plpgsql as $$
begin
  begin execute sql; exception when others then raise notice 'ok: % (%)', msg, sqlerrm; return; end;
  raise exception 'FAIL: % (no error)', msg;
end $$;

delete from net.sent;
insert into dc_admin_sessions (token_hash, expires_at) values (dc_hash('good'), now() + interval '1 hour'),
                                                               (dc_hash('old'), now() - interval '1 minute');
update dc_job_state set value = now() - interval '1 second' where key = 'liebrary_drafts_notified';

-- Sessions
select pg_temp.fails($$select dc_liebrary_list('nope')$$, 'wrong session refused');
select pg_temp.fails($$select dc_liebrary_list('old')$$, 'expired session refused');
select pg_temp.ok(jsonb_typeof(dc_liebrary_list('good')->'questions') = 'array', 'good session lists questions');

-- Nothing new yet: no email.
select pg_temp.ok(dc_liebrary_drafts_digest() = 0, 'no new drafts, no email');
select pg_temp.ok(pg_temp.sends() = 0, 'still no email');

-- Two test drafts in one batch -> one email listing both, with a CSV.
insert into dc_questions (kind, question, answer, house_lies, source_url)
values ('general', 'LBTEST one?', 'Answer one', '{Lie A,Lie B}', 'https://example.com/1'),
       ('general', 'LBTEST "two", Málaga?', '=1+1', '{}', null);
select pg_temp.ok(dc_liebrary_drafts_digest() = 2, 'digest counts 2');
select pg_temp.ok(pg_temp.sends() = 1, 'one email for the batch');
select pg_temp.ok(pg_temp.mail()->>'subject' = 'Liebrary: 2 new questions to review', 'subject');
select pg_temp.ok(pg_temp.mail()->'content'->0->>'value' = E'LBTEST one?\nAnswer: Answer one\nLies: Lie A / Lie B\nSource: https://example.com/1\n\nLBTEST "two", Málaga?\nAnswer: =1+1\nLies: none\nSource: none\n\nReview them: https://crackem.us/liebation/admin#liebrary', 'body lists both, no source = none');
select pg_temp.ok(pg_temp.mail()->'attachments'->0->>'type' = 'text/csv' and pg_temp.mail()->'attachments'->0->>'filename' like 'liebrary-drafts-____-__-__.csv', 'csv attached');
select pg_temp.ok(pg_temp.csv() = chr(65279) || E'question,answer,source\r\n"LBTEST one?","Answer one","https://example.com/1"\r\n"LBTEST ""two"", Málaga?","''=1+1",""\r\n', 'csv: quoted, quotes doubled, formula guarded, accents kept');
select pg_temp.ok(dc_liebrary_drafts_digest() = 0, 'next run sends nothing');
select pg_temp.ok(pg_temp.sends() = 1, 'still one email');

-- 30 in one batch -> one email, 25 listed + "+ 5 more", all 30 in the CSV
-- (one transaction here, so give the second batch a later time explicitly)
insert into dc_questions (kind, question, answer, source_url, created_at)
  select 'general', 'LBTEST bulk ' || g, 'a', 'https://example.com', now() + interval '1 minute' from generate_series(1, 30) g;
select pg_temp.ok(dc_liebrary_drafts_digest() = 30, 'bulk counted');
select pg_temp.ok(pg_temp.sends() = 2 and pg_temp.mail()->'content'->0->>'value' like E'%\n\n+ 5 more (all 30 are in the attached CSV)\n\nReview them:%'
                  and pg_temp.mail()->>'subject' = 'Liebrary: 30 new questions to review', 'one email, 25 listed + 5 more');
select pg_temp.ok(array_length(string_to_array(pg_temp.csv(), E'\r\n'), 1) = 32, 'csv has header + 30 rows');

-- Status rules
select id as q1 from dc_questions where question = 'LBTEST one?' \gset
select id as q2 from dc_questions where question = 'LBTEST "two", Málaga?' \gset
select pg_temp.fails(format($$select dc_liebrary_set_status('good', %s, 'approved')$$, :q2), 'no source: approve refused');
select pg_temp.fails($$select dc_liebrary_set_status('good', (select id from dc_questions where question = 'LBTEST one?'), 'live')$$, 'unknown status refused');
select pg_temp.fails($$select dc_liebrary_set_status('nope', (select id from dc_questions where question = 'LBTEST one?'), 'approved')$$, 'status needs a session');
select dc_liebrary_set_status('good', :q1, 'approved');
select pg_temp.ok((select status = 'approved' and approved_at is not null and reviewed_at is not null from dc_questions where id = :q1), 'approve stamps approved_at, reviewed_at');

-- Edit keeps approved; can't edit away the source of an approved question
select dc_liebrary_save('good', jsonb_build_object('id', :q1, 'question', 'LBTEST one edited?', 'house_lies', '["X","  ","Y"]'::jsonb, 'family_safe', false));
select pg_temp.ok((select status = 'approved' and question = 'LBTEST one edited?' and house_lies = '{X,Y}' and not family_safe and source_url = 'https://example.com/1'
                     from dc_questions where id = :q1), 'edit keeps approved and source, trims lies');
select pg_temp.fails(format($$select dc_liebrary_save('good', jsonb_build_object('id', %s, 'source_url', ''))$$, :q1), 'approved question keeps a source');
select pg_temp.ok((select dc_liebrary_save('good', jsonb_build_object('id', :q1, 'status', 'draft'))) is not null
                  and (select status from dc_questions where id = :q1) = 'approved', 'save ignores status (status only via set_status)');
-- Local needs a market
select pg_temp.fails(format($$select dc_liebrary_save('good', jsonb_build_object('id', %s, 'kind', 'local'))$$, :q2), 'local without market refused');
select dc_liebrary_save('good', jsonb_build_object('id', :q2, 'kind', 'local', 'market_id', 'test', 'source_url', 'https://example.com/2'));
select pg_temp.ok((select kind = 'local' and market_id = 'test' from dc_questions where id = :q2), 'local with market saved');
select dc_liebrary_save('good', jsonb_build_object('id', :q2, 'kind', 'general'));
select pg_temp.ok((select kind = 'general' and market_id is null from dc_questions where id = :q2), 'back to general clears market');

-- Retire, back to draft, reject
select dc_liebrary_set_status('good', :q1, 'retired');
select pg_temp.ok((select status from dc_questions where id = :q1) = 'retired', 'retired');
select dc_liebrary_set_status('good', :q1, 'draft');
select pg_temp.ok((select status = 'draft' and reviewed_at is null from dc_questions where id = :q1), 'back to draft clears reviewed_at');
select dc_liebrary_set_status('good', :q2, 'rejected');
select pg_temp.ok((select status = 'rejected' and reviewed_at is not null from dc_questions where id = :q2), 'reject stamps reviewed_at');
select pg_temp.ok((dc_liebrary_set_status('good', :q2, 'draft'))->>'was' = 'rejected', 'set_status reports previous status (undo)');

-- Picker: only approved
select pg_temp.ok(position('x.status = ''approved''' in (select prosrc from pg_proc where proname = 'dc_pick_question')) > 0, 'picker filters approved');

-- Grants
select pg_temp.ok(not has_function_privilege('anon', 'dc_liebrary_drafts_digest()', 'execute'), 'digest not callable by anon');
select pg_temp.ok(not has_function_privilege('anon', 'dc_question_save(jsonb, uuid)', 'execute'), 'inner save not callable by anon');
select pg_temp.ok(not has_function_privilege('anon', 'email_aubrey_csv(text, text, text, text)', 'execute'), 'csv email not callable by anon');
select pg_temp.ok(has_function_privilege('anon', 'dc_liebrary_list(text)', 'execute'), 'list callable by page (session checked inside)');

rollback;
\echo ALL PASSED
