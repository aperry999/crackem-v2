-- Liebrary email gets a CSV of the new drafts (Aubrey, Dec 18): columns question, answer, source.
-- All new drafts go in the CSV, including the ones past the 25 listed in the email body.

-- Like email_aubrey, plus one attachment. An email problem never blocks anything.
create or replace function email_aubrey_csv(p_subject text, p_body text, p_filename text, p_csv text) returns void
language plpgsql volatile security definer set search_path = public as $$
declare k text;
begin
  select decrypted_secret into k from vault.decrypted_secrets where name = 'sendgrid_api_key';
  if k is null then return; end if;
  perform net.http_post(
    url := 'https://api.sendgrid.com/v3/mail/send',
    headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Content-Type', 'application/json'),
    body := jsonb_build_object(
      'personalizations', jsonb_build_array(jsonb_build_object('to', jsonb_build_array(jsonb_build_object('email', 'aperry@crackem.beer')))),
      'from', jsonb_build_object('email', 'alerts@whatscrackin.us', 'name', 'Crackem app'),
      'subject', p_subject,
      'content', jsonb_build_array(jsonb_build_object('type', 'text/plain', 'value', p_body)),
      'attachments', jsonb_build_array(jsonb_build_object(
        'content', translate(encode(convert_to(p_csv, 'UTF8'), 'base64'), E'\n', ''),
        'type', 'text/csv', 'filename', p_filename, 'disposition', 'attachment'))));
exception when others then
  raise warning 'email_aubrey_csv failed: %', sqlerrm;
end;
$$;
revoke execute on function email_aubrey_csv(text, text, text, text) from public, anon, authenticated;

-- One CSV cell: quoted, quotes doubled, and a leading = + - @ (or tab/CR) prefixed with ' so a
-- spreadsheet shows it as text instead of running it as a formula.
create or replace function csv_cell(p text) returns text
language sql immutable set search_path = public as $$
  select '"' || replace(case when coalesce(p, '') ~ '^[=+\-@\t\r]' then '''' || p else coalesce(p, '') end, '"', '""') || '"';
$$;
revoke execute on function csv_cell(text) from public, anon, authenticated;

create or replace function dc_liebrary_drafts_digest() returns int
language plpgsql volatile security definer set search_path = public as $$
declare
  last_at timestamptz;
  n int;
  newest timestamptz;
  body text;
  csv text;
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
  if n > 25 then body := body || E'\n\n+ ' || (n - 25) || ' more (all ' || n || ' are in the attached CSV)'; end if;
  body := body || E'\n\nReview them: https://crackem.us/liebation/admin#liebrary';
  -- BOM so Excel reads accents (Málaga) correctly; CRLF line ends.
  select chr(65279) || E'question,answer,source\r\n'
         || string_agg(csv_cell(q.question) || ',' || csv_cell(q.answer) || ',' || csv_cell(nullif(trim(q.source_url), '')),
                       E'\r\n' order by q.created_at, q.id) || E'\r\n'
    into csv
    from dc_questions q where q.status = 'draft' and q.created_at > last_at;
  perform email_aubrey_csv('Liebrary: ' || n || case when n = 1 then ' new question' else ' new questions' end || ' to review',
                           body, 'liebrary-drafts-' || to_char(now() at time zone 'America/New_York', 'YYYY-MM-DD') || '.csv', csv);
  update dc_job_state set value = newest where key = 'liebrary_drafts_notified';
  return n;
end;
$$;
revoke execute on function dc_liebrary_drafts_digest() from public, anon, authenticated;
