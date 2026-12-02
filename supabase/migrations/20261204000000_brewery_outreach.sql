-- First-check-in email to the brewery (Aubrey, Dec 2). US only.
-- The nightly website reader saves the email a brewery publishes on its own website as the
-- venue's admin email (never from sites that say not to harvest addresses). On a brewery's
-- first confirmed Crackem check-in it is queued here; the nightly run drafts a short personal
-- email in Aubrey's Gmail (aperry@crackem.beer) and Aubrey reviews and sends each one.
-- CAN-SPAM: honest sender and subject, Crackem's postal address, and a "reply STOP" opt-out
-- that is recorded here and honoured (the address is never emailed again).

alter table markets add column if not exists country text;     -- ISO code; only 'US' is emailed
update markets set country = 'US'
 where id in ('orlando', 'charlotte', 'pittsburgh', 'tallahassee', 'jacksonville') or id like 'us-%';
update markets set country = 'ES' where id = 'malaga';

alter table venues add column if not exists admin_email text;
alter table venues add column if not exists admin_email_source text;   -- page it was published on, or 'brewery'

create table if not exists venue_outreach (
  venue_id         text primary key references venues(id) on delete cascade,
  first_checkin_at timestamptz not null default now(),
  email            text,                     -- the address drafted to (admin_email at the time)
  drafted_at       timestamptz,
  draft_id         text,                     -- Gmail draft id
  skipped          text,                     -- why no draft: no_email, opted_out, already_emailed
  opted_out_at     timestamptz
);
alter table venue_outreach enable row level security;   -- service key only

-- Addresses that replied STOP (or asked not to be emailed). Never drafted to again.
create table if not exists email_optouts (
  email      text primary key,
  venue_id   text,
  created_at timestamptz not null default now()
);
alter table email_optouts enable row level security;

create or replace function queue_venue_outreach() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'confirmed' and (tg_op = 'INSERT' or old.status is distinct from 'confirmed')
     and exists (select 1 from venues v join markets m on m.id = v.market_id
                  where v.id = new.venue_id and m.country = 'US')
     and not exists (select 1 from checkins c where c.venue_id = new.venue_id
                       and c.status = 'confirmed' and c.id <> new.id) then
    insert into venue_outreach (venue_id) values (new.venue_id) on conflict (venue_id) do nothing;
  end if;
  return new;
end;
$$;
drop trigger if exists checkins_queue_outreach on checkins;
create trigger checkins_queue_outreach after insert or update of status on checkins
  for each row execute function queue_venue_outreach();

-- Website emails from the nightly run: fills or refreshes admin_email, never replacing one the
-- brewery gave us itself. p_rows: [{id, email, source}]
create or replace function set_admin_emails(p_rows jsonb)
returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update venues v set admin_email = lower(x.email), admin_email_source = x.source, updated_at = now()
    from jsonb_to_recordset(p_rows) as x(id text, email text, source text)
   where v.id = x.id and x.email is not null
     and v.admin_email_source is distinct from 'brewery'
     and v.admin_email is distinct from lower(x.email);
  get diagnostics n = row_count;
  return n;
end;
$$;
revoke execute on function set_admin_emails(jsonb) from public, anon, authenticated;
