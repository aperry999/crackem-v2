-- Last Call engine test on fake data only. Fails loudly on any broken rule.
\set ON_ERROR_STOP 1
set search_path = lastcall, public;
select setseed(0.42) \g /dev/null

insert into breweries values ('fake-brewery', 'Fake Brewing Co (test)', 'America/New_York');
insert into people (name, email, dob, excluded)
select 'Test Person ' || g, 'tester' || g || '@example.test',
       case when g in (39, 40) then date '2008-06-01' else date '1990-01-01' end,   -- 39, 40 under 21
       g = 38                                                                       -- 38 = brewery staff
  from generate_series(1, 40) g;
insert into programs (brewery_id, month, prize, prize_value) values ('fake-brewery', '2027-02-01', 'Test prize', 100);

-- Schedule: Feb 2027 has 28 days -> entries Feb 1-27, finale Feb 28 7 pm ET.
do $$ declare s record; begin
  select * into s from lastcall.schedule(1);
  assert s.last_entry_day = '2027-02-27' and s.finale_date = '2027-02-28', 'schedule wrong: ' || s::text;
  assert s.finale_at = timestamptz '2027-02-28 19:00 America/New_York', 'finale time wrong';
end $$;

-- Visits: person 1 comes every day (to hit the cap); others randomly; nobody on Mondays (closed).
do $$
declare d date; p int; r text; at timestamptz;
begin
  for d in select generate_series(date '2027-01-31', date '2027-03-01', interval '1 day')::date loop
    for p in 1..40 loop
      exit when extract(isodow from d) = 1;
      if p = 1 or random() < 0.12 then
        at := (d + time '18:30') at time zone 'America/New_York';
        r := lastcall.add_entry(1, p, 'app', at);
        -- a mail letter received the same business day must not add a second entry
        if r = 'ok' and p = 2 then
          assert lastcall.add_entry(1, p, 'mail', at + interval '1 hour') = 'duplicate', 'mail+app same day allowed';
        end if;
        if d < '2027-02-01' or d > '2027-02-27' then assert r = 'outside_month', 'outside month entry: ' || d; end if;
        if p in (39, 40) and r <> 'outside_month' then assert r = 'under_21', 'under 21 allowed'; end if;
        if p = 38 and r <> 'outside_month' then assert r = 'excluded', 'staff allowed'; end if;
      end if;
    end loop;
    -- the 9 a.m. job for the next morning
    perform lastcall.run_due(((d + 1) + time '09:00') at time zone 'America/New_York');
  end loop;
end $$;

-- 1:30 a.m. still counts as the previous entry day.
do $$ begin
  assert lastcall.entry_day('America/New_York', timestamptz '2027-02-10 01:30 America/New_York') = '2027-02-09', 'entry day boundary';
end $$;

do $$
declare n_draws int; n_nowin int; n_tix int; bad int; maxheld int;
begin
  select count(*), count(*) filter (where no_winner) into n_draws, n_nowin from lastcall.draws where drawn_at is not null;
  select count(*) into n_tix from lastcall.tickets;
  assert n_draws = 27, 'expected 27 drawings, got ' || n_draws;
  assert n_nowin >= 4, 'Mondays should be no-winner days, got ' || n_nowin;
  assert n_tix = n_draws - n_nowin, 'tickets <> winning days';
  select max(c) into maxheld from (select count(*) c from lastcall.tickets group by person_id) x;
  assert maxheld <= 3, 'cap broken: ' || maxheld;
  select count(*) into bad from lastcall.draws where drawn_at is not null and not lastcall.verify_draw(id);
  assert bad = 0, bad || ' drawings fail verification';
  assert (select count(*) from lastcall.tickets t join lastcall.people p on p.id = t.person_id
           where p.excluded or p.dob > date '2006-02-28') = 0, 'ineligible winner';
  -- running the 9 a.m. job twice draws nothing new
  assert lastcall.run_due(timestamptz '2027-02-15 10:00 America/New_York') = 0, 'double draw';
end $$;

-- Finale at 7 pm on Feb 28, 25 s per knockout.
select lastcall.start_finale(1, timestamptz '2027-02-28 19:00 America/New_York');
do $$
declare n int := (select count(*) from lastcall.tickets); s jsonb;
begin
  s := lastcall.finale_state(1, timestamptz '2027-02-28 18:59 America/New_York');
  assert s->>'phase' = 'before', 'before phase';
  s := lastcall.finale_state(1, timestamptz '2027-02-28 19:00:51 America/New_York');
  assert s->>'phase' = 'live' and jsonb_array_length(s->'out') = 2, 'two out after 51 s: ' || s::text;
  s := lastcall.finale_state(1, timestamptz '2027-02-28 21:00 America/New_York');
  assert s->>'phase' = 'done' and (s->>'left')::int = 1 and s->>'winner_ticket' is not null, 'finale end: ' || s::text;
  assert jsonb_array_length(s->'out') = n - 1, 'every other ticket knocked out';
  assert lastcall.start_finale(1, now())->>'reason' = 'already_started', 'finale restarted';
end $$;

-- Report
select count(*) filter (where drawn_at is not null) drawings, count(*) filter (where no_winner) no_winner_days,
       (select count(*) from lastcall.tickets) finale_tickets,
       (select count(*) from lastcall.entries) entries
  from lastcall.draws;
select t.id ticket, p.name, d.entry_day won_on from lastcall.tickets t join lastcall.people p on p.id = t.person_id
  join lastcall.draws d on d.id = t.draw_id where t.id = (lastcall.finale_state(1, timestamptz '2027-03-02')->>'winner_ticket')::bigint;
\echo 'ALL CHECKS PASSED'
select p.name, count(*) finale_tickets from lastcall.tickets t join lastcall.people p on p.id = t.person_id group by 1 order by 2 desc limit 3;
