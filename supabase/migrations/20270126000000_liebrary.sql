-- Liebrary review (Aubrey, Dec 18): review, edit, approve and reject Liebation questions from
-- crackem.us/liebation/admin, plus an hourly email when new drafts land.
--
-- The admin page signs in with an emailed code and a session token (dc_admin_sessions), not with
-- Supabase Auth, so is_admin() is false there. The page gets its own dc_liebrary_* functions that
-- check the session token; the app's dc_admin_* functions (is_admin()) share the same rules.
--
-- Already true before this migration (checked live 12-18): dc_questions.status already has
-- check (status in ('draft','approved','rejected','retired')), and dc_pick_question only picks
-- status = 'approved'. Neither changes here.

alter table dc_questions add column if not exists reviewed_at timestamptz;

-- Small key/time table for scheduled jobs.
create table if not exists dc_job_state (
  key   text primary key,
  value timestamptz not null
);
alter table dc_job_state enable row level security;
revoke all on dc_job_state from anon, authenticated;
-- Start now, so the drafts that already exist don't trigger an email.
insert into dc_job_state (key, value) values ('liebrary_drafts_notified', now()) on conflict (key) do nothing;

create or replace function dc_admin_session_ok(p_session text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from dc_admin_sessions
                  where token_hash = dc_hash(p_session) and expires_at > now());
$$;
revoke execute on function dc_admin_session_ok(text) from public, anon, authenticated;

-- One place for status rules, used by the app (is_admin) and the web admin (session).
-- Approving needs a source. Approve/reject stamp reviewed_at; back to draft clears it.
create or replace function dc_question_set_status(p_id bigint, p_status text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare q dc_questions;
begin
  if p_status is null or p_status not in ('draft', 'approved', 'rejected', 'retired') then
    raise exception 'bad status: %', coalesce(p_status, 'null');
  end if;
  select * into q from dc_questions where id = p_id for update;
  if not found then raise exception 'no such question'; end if;
  if p_status = 'approved' and nullif(trim(coalesce(q.source_url, '')), '') is null then
    raise exception 'Add a source before approving.';
  end if;
  update dc_questions
     set status = p_status,
         approved_at = case when p_status = 'approved' then coalesce(approved_at, now()) else approved_at end,
         reviewed_at = case when p_status in ('approved', 'rejected') then now()
                            when p_status = 'draft' then null else reviewed_at end
   where id = p_id;
  return jsonb_build_object('id', p_id, 'status', p_status, 'was', q.status);
end;
$$;
revoke execute on function dc_question_set_status(bigint, text) from public, anon, authenticated;

-- Save (insert or edit). Editing keeps the current status unless p.status is given, so editing an
-- approved question keeps it approved (before, an edit without status turned it back to draft).
create or replace function dc_question_save(p jsonb, p_by uuid) returns bigint
language plpgsql volatile security definer set search_path = public as $$
declare
  qid bigint := (p->>'id')::bigint;
  st text := p->>'status';
  src text := nullif(trim(coalesce(p->>'source_url', '')), '');
begin
  if st is not null and st not in ('draft', 'approved', 'rejected', 'retired') then
    raise exception 'bad status: %', st;
  end if;
  if nullif(trim(coalesce(p->>'question', '')), '') is null and qid is null then raise exception 'question is empty'; end if;
  if qid is null then
    st := coalesce(st, 'draft');
    if st = 'approved' and src is null then raise exception 'Add a source before approving.'; end if;
    insert into dc_questions (kind, venue_id, market_id, question, answer, house_lies, source_url, family_safe,
                              status, approved_at, reviewed_at, created_by)
    values (coalesce(p->>'kind', 'general'), nullif(p->>'venue_id', ''), nullif(p->>'market_id', ''),
            trim(p->>'question'), trim(p->>'answer'),
            coalesce(array(select trim(x) from jsonb_array_elements_text(p->'house_lies') x where trim(x) <> ''), '{}'),
            src, coalesce((p->>'family_safe')::boolean, true), st,
            case when st = 'approved' then now() end, case when st in ('approved', 'rejected') then now() end, p_by)
    returning id into qid;
  else
    if not exists (select 1 from dc_questions where id = qid) then raise exception 'no such question'; end if;
    if coalesce(st, (select status from dc_questions where id = qid)) = 'approved'
       and (case when p ? 'source_url' then src else (select source_url from dc_questions where id = qid) end) is null then
      raise exception 'Add a source before approving.';
    end if;
    update dc_questions set
           kind        = coalesce(p->>'kind', kind),
           venue_id    = case when p ? 'venue_id' then nullif(p->>'venue_id', '') else venue_id end,
           market_id   = case when p ? 'market_id' then nullif(p->>'market_id', '')
                              when coalesce(p->>'kind', kind) = 'general' then null else market_id end,
           question    = coalesce(nullif(trim(p->>'question'), ''), question),
           answer      = coalesce(nullif(trim(p->>'answer'), ''), answer),
           house_lies  = case when p ? 'house_lies' then
                           coalesce(array(select trim(x) from jsonb_array_elements_text(p->'house_lies') x where trim(x) <> ''), '{}')
                         else house_lies end,
           source_url  = case when p ? 'source_url' then src else source_url end,
           family_safe = coalesce((p->>'family_safe')::boolean, family_safe),
           status      = coalesce(st, status),
           approved_at = case when coalesce(st, status) = 'approved' then coalesce(approved_at, now()) else approved_at end,
           reviewed_at = case when st in ('approved', 'rejected') and st is distinct from status then now()
                              when st = 'draft' then null else reviewed_at end
     where id = qid;
  end if;
  return qid;
end;
$$;
revoke execute on function dc_question_save(jsonb, uuid) from public, anon, authenticated;

-- The app's admin functions now use the same rules.
create or replace function dc_admin_set_question_status(p_id bigint, p_status text) returns void
language plpgsql volatile security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  perform dc_question_set_status(p_id, p_status);
end;
$$;

create or replace function dc_admin_save_question(p jsonb) returns bigint
language plpgsql volatile security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  return dc_question_save(p, auth.uid());
end;
$$;

-- Web admin (session token).
create or replace function dc_liebrary_list(p_session text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not dc_admin_session_ok(p_session) then raise exception 'not allowed'; end if;
  return jsonb_build_object(
    'questions', (select coalesce(jsonb_agg(jsonb_build_object(
                    'id', q.id, 'kind', q.kind, 'venue_id', q.venue_id, 'market_id', q.market_id,
                    'venue', v.name, 'market', m.name, 'question', q.question, 'answer', q.answer,
                    'house_lies', to_jsonb(q.house_lies), 'source_url', q.source_url,
                    'family_safe', q.family_safe, 'status', q.status, 'created_at', q.created_at,
                    'approved_at', q.approved_at, 'reviewed_at', q.reviewed_at,
                    'used', (select count(*) from dc_night_questions nq where nq.question_id = q.id))
                  order by q.created_at, q.id), '[]')
                  from dc_questions q left join venues v on v.id = q.venue_id left join markets m on m.id = q.market_id),
    'markets', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name) order by name), '[]') from markets));
end;
$$;
revoke execute on function dc_liebrary_list(text) from public;
grant execute on function dc_liebrary_list(text) to anon, authenticated;

create or replace function dc_liebrary_set_status(p_session text, p_id bigint, p_status text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
begin
  if not dc_admin_session_ok(p_session) then raise exception 'not allowed'; end if;
  return dc_question_set_status(p_id, p_status);
end;
$$;
revoke execute on function dc_liebrary_set_status(text, bigint, text) from public;
grant execute on function dc_liebrary_set_status(text, bigint, text) to anon, authenticated;

create or replace function dc_liebrary_save(p_session text, p jsonb) returns bigint
language plpgsql volatile security definer set search_path = public as $$
begin
  if not dc_admin_session_ok(p_session) then raise exception 'not allowed'; end if;
  if p->>'id' is null then raise exception 'edit only'; end if;
  return dc_question_save(p - 'status', null);
end;
$$;
revoke execute on function dc_liebrary_save(text, jsonb) from public;
grant execute on function dc_liebrary_save(text, jsonb) to anon, authenticated;

-- Hourly email listing drafts created since the last email. One email per batch.
create or replace function dc_liebrary_drafts_digest() returns int
language plpgsql volatile security definer set search_path = public as $$
declare
  last_at timestamptz;
  n int;
  newest timestamptz;
  body text;
begin
  select value into last_at from dc_job_state where key = 'liebrary_drafts_notified' for update;
  if last_at is null then
    insert into dc_job_state (key, value) values ('liebrary_drafts_notified', now())
      on conflict (key) do nothing;
    return 0;
  end if;
  select count(*), max(created_at) into n, newest
    from dc_questions where status = 'draft' and created_at > last_at;
  if n = 0 then return 0; end if;
  select string_agg(
           q.question || E'\nAnswer: ' || q.answer
           || E'\nLies: ' || coalesce(nullif(array_to_string(q.house_lies, ' / '), ''), 'none')
           || E'\nSource: ' || coalesce(nullif(trim(q.source_url), ''), 'none'),
           E'\n\n' order by q.created_at, q.id)
    into body
    from (select * from dc_questions where status = 'draft' and created_at > last_at
           order by created_at, id limit 25) q;
  if n > 25 then body := body || E'\n\n+ ' || (n - 25) || ' more'; end if;
  body := body || E'\n\nReview them: https://crackem.us/liebation/admin#liebrary';
  perform email_aubrey('Liebrary: ' || n || case when n = 1 then ' new question' else ' new questions' end || ' to review', body);
  update dc_job_state set value = newest where key = 'liebrary_drafts_notified';
  return n;
end;
$$;
revoke execute on function dc_liebrary_drafts_digest() from public, anon, authenticated;

select cron.unschedule('dc-liebrary-drafts-digest') where exists (select 1 from cron.job where jobname = 'dc-liebrary-drafts-digest');
select cron.schedule('dc-liebrary-drafts-digest', '33 * * * *', 'select public.dc_liebrary_drafts_digest()');
