-- Liebation night report email (Aubrey, Dec 25): a plain-text summary to Aubrey right after each
-- game ends. Players, check-ins, returning customers, timing, winner, rematch, promo images,
-- league status and the estimated bill. No questions or bluffs (Aubrey: not needed).
-- Sent by a 20-second job once the night is finished and any rematch vote is over.

alter table dc_nights add column if not exists report_sent_at timestamptz;

create or replace function dc_money(p_cents numeric) returns text
language sql immutable as $$
  select '$' || case when p_cents % 100 = 0 then to_char(p_cents / 100, 'FM999,990')
                     else to_char(p_cents / 100.0, 'FM999,990.00') end;
$$;

create or replace function dc_night_report(p_night bigint) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  n dc_nights;
  v venues;
  tz text;
  b dc_bills;
  t_start timestamptz;
  joined int; staff int; leftn int; checked int; retn int; firsttime int;
  promos int;
  yes_v int; no_v int;
  win text; win_score int;
  parent_start timestamptz;
  mins numeric;
  lines text[] := '{}';
  subj text;
begin
  select * into n from dc_nights where id = p_night;
  if not found then return null; end if;
  select * into v from venues where id = n.venue_id;
  tz := venue_tz(n.venue_id);
  select * into b from dc_bills where night_id = p_night;
  t_start := coalesce(n.started_at, n.starts_at);
  mins := round(extract(epoch from (n.finished_at - t_start)) / 60);

  select count(*), count(*) filter (where p.is_admin), count(*) filter (where p.left_at is not null),
         count(*) filter (where not p.is_admin and exists (select 1 from checkins c where c.id = p.checkin_id and c.status = 'confirmed')),
         count(*) filter (where not p.is_admin and exists (
             select 1 from checkins c where c.user_id = p.user_id and c.venue_id = n.venue_id and c.status = 'confirmed'
                and (c.created_at at time zone tz)::date < n.local_date))
    into joined, staff, leftn, checked, retn
    from dc_players p where p.night_id = p_night;
  firsttime := joined - staff - retn;

  promos := case when n.promo_ids is not null then cardinality(n.promo_ids)
                 else (select count(*) from dc_promos where venue_id = n.venue_id and active
                         and (starts_on is null or starts_on <= n.local_date) and (ends_on is null or ends_on >= n.local_date)) end;
  select count(*) filter (where yes), count(*) filter (where not yes) into yes_v, no_v
    from dc_rematch_votes where night_id = p_night;
  select dc_label(p_night, p.user_id), p.score into win, win_score
    from dc_players p where p.night_id = p_night and p.place = 1;

  subj := 'Liebation report: ' || v.name || ', ' || to_char(t_start at time zone tz, 'Dy Mon FMDD, FMHH12:MI AM')
          || ' - ' || (joined - staff) || ' player' || case when joined - staff = 1 then '' else 's' end
          || ', est. ' || dc_money(coalesce(b.amount_cents, 0));

  lines := lines || (v.name || coalesce(' (' || nullif(v.town, '') || ')', ''));
  lines := lines || (to_char(t_start at time zone tz, 'FMDay, FMMonth FMDD') || ', '
                     || to_char(t_start at time zone tz, 'FMHH12:MI AM') || ' to '
                     || to_char(n.finished_at at time zone tz, 'FMHH12:MI AM') || ' (' || mins || ' min, ' || tz || ')');
  if n.parent_night_id is not null then
    select coalesce(started_at, starts_at) into parent_start from dc_nights where id = n.parent_night_id;
    lines := lines || ('Rematch of the ' || to_char(parent_start at time zone tz, 'FMHH12:MI AM') || ' game.');
  end if;
  if v.test_owner is not null then lines := lines || 'Test brewery.'::text; end if;
  lines := lines || ''::text;

  lines := lines || 'PLAYERS'::text;
  if joined = 0 then
    lines := lines || 'Nobody joined this game.'::text;
  elsif joined = staff then
    lines := lines || ('No customers joined, only ' || staff || ' Crackem staff.');
    if leftn > 0 then lines := lines || (leftn || ' left before the end'); end if;
  else
    lines := lines || ((joined - staff) || ' customer' || case when joined - staff = 1 then '' else 's' end
                       || case when staff > 0 then ' plus ' || staff || ' Crackem staff' else '' end);
    lines := lines || (checked || ' of ' || (joined - staff) || ' customers had a confirmed check-in');
    lines := lines || (retn || ' had visited before, ' || firsttime || ' first visit');
    if leftn > 0 then lines := lines || (leftn || ' left before the end'); end if;
  end if;
  lines := lines || ''::text;

  lines := lines || 'RESULT'::text;
  lines := lines || case when win is not null then 'Winner: ' || win || ' (' || to_char(win_score, 'FM999,990') || ' points)'
                         else 'No winner: no customer qualified (a confirmed check-in is needed to place).' end;
  lines := lines || case
    when n.rematch_state = 'created' then 'Rematch: played (' || yes_v || ' yes, ' || no_v || ' no). It gets its own report.'
    when n.rematch_state = 'declined' then 'Rematch: offered, not played (' || yes_v || ' yes, ' || no_v || ' no)'
    else 'Rematch: not offered' end;
  lines := lines || case when n.league_counted then 'City league: this night counts toward the month'
                         else 'City league: did not count (needs 5 eligible customers, had ' || coalesce(n.league_eligible, 0) || ')' end;
  lines := lines || ('Promo images on the TV: ' || case when promos = 0 then 'none uploaded' else promos::text end);
  lines := lines || ''::text;

  lines := lines || 'ESTIMATED COST'::text;
  if b.night_id is null then
    lines := lines || 'No bill recorded.'::text;
  else
    lines := lines || (dc_money(b.amount_cents) || ' for ' || b.player_count || ' billable player'
                       || case when b.player_count = 1 then '' else 's' end);
    lines := lines || (dc_money(b.rate_cents) || ' per player, free under ' || b.free_under
                       || ' players, capped at ' || dc_money(b.cap_cents));
    lines := lines || 'Billable = customers who wrote at least one answer. Staff are never billed.'::text;
    if n.parent_night_id is not null then lines := lines || 'Rematches are free.'::text;
    elsif n.no_charge then lines := lines || 'This night was marked no charge.'::text;
    elsif b.player_count < b.free_under then lines := lines || 'Under the minimum, so free.'::text;
    end if;
    lines := lines || 'Nothing is charged during the pilot; this is the amount it would be.'::text;
  end if;

  return jsonb_build_object('subject', subj, 'body', array_to_string(lines, E'\n'));
end $$;
revoke execute on function dc_night_report(bigint) from public, anon, authenticated;

-- Send once a night is finished and its rematch vote (if any) is over, or 15 minutes after the
-- end at the latest.
create or replace function dc_send_night_reports() returns int
language plpgsql volatile security definer set search_path = public as $$
declare
  r record;
  rep jsonb;
  c int := 0;
begin
  for r in select id from dc_nights
            where status = 'finished' and report_sent_at is null
              and finished_at > now() - interval '2 days'
              and (coalesce(rematch_state, '') <> 'voting' or finished_at < now() - interval '15 minutes')
            order by id
            for update skip locked loop
    update dc_nights set report_sent_at = now() where id = r.id;
    rep := dc_night_report(r.id);
    if rep is not null then perform email_aubrey(rep->>'subject', rep->>'body'); end if;
    c := c + 1;
  end loop;
  return c;
end $$;
revoke execute on function dc_send_night_reports() from public, anon, authenticated;

-- Nights that ended before this existed don't get a report (except the Dec 24 7:25 PM game at
-- KP's, night 15, sent once as the first sample).
update dc_nights set report_sent_at = coalesce(finished_at, now())
 where status = 'finished' and report_sent_at is null and id <> 15;

select cron.unschedule('dc-night-reports') where exists (select 1 from cron.job where jobname = 'dc-night-reports');
select cron.schedule('dc-night-reports', '20 seconds', 'select public.dc_send_night_reports()');
